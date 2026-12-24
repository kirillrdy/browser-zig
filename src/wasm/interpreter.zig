const std = @import("std");
const Vm = @import("../js/Vm.zig");
const code = @import("code.zig");
const Instruction = code.Instruction;
const Numeric = code.Numeric;
const numeric = @import("numeric.zig");
const store = @import("store.zig");
const Function = store.Function;
const Instance = store.Instance;
const Memory = store.Memory;
const Module = @import("Module.zig");
const convert = @import("convert.zig");

pub const Trap = numeric.Trap || error{ Unreachable, OutOfBounds, TableOutOfBounds, ElementOutOfBounds, DataOutOfBounds, BadIndirectCall, StackOverflow };
pub const Error = Trap || Vm.Error;

/// Calls a function of an instance. The arguments are replaced by the results.
pub fn call(vm: *Vm, f: *Function, args: []const u64, results: []u64) Error!void {
    const state = &vm.wasm;
    try state.prepare();
    const top = state.top;
    const depth = state.depth;
    defer {
        state.top = top;
        state.depth = depth;
    }
    if (state.stack.len - top < @max(args.len, results.len)) return error.StackOverflow;
    @memcpy(state.stack[top..][0..args.len], args);
    switch (f.kind) {
        .wasm => try run(vm, f, state.stack.ptr + top),
        .host => {
            state.top = top + @max(args.len, results.len);
            try convert.callHost(vm, f, state.stack.ptr + top);
        },
    }
    @memcpy(results, state.stack[top..][0..results.len]);
}

inline fn low(v: u64) u32 {
    return @truncate(v);
}

fn within(length: usize, at: u32, count: u32) bool {
    return @as(u64, at) + count <= length;
}

/// Checks that the stack has room for a function's frame, and clears its locals.
inline fn open(state: *store.State, slots: [*]u64, body: *const code.Code) Trap!void {
    const used = slots - state.stack.ptr;
    if (used + body.frame_size > state.stack.len) return error.StackOverflow;
    @memset(slots[body.param_count..body.local_count], 0);
}

fn run(vm: *Vm, entry: *Function, base: [*]u64) Error!void {
    const state = &vm.wasm;
    const first_depth = state.depth;
    var depth = first_depth;
    var slots = base;
    var body = entry.kind.wasm.body;
    var instance = entry.kind.wasm.instance;
    try open(state, slots, body);

    var bytes: [*]u8 = undefined;
    var length: usize = 0;
    if (instance.memory) |m| {
        bytes = m.region.ptr;
        length = m.bytes().len;
    }
    var callee: *Function = undefined;
    var ip = body.instructions.ptr;

    sw: switch (ip[0].op) {
        .copy => {
            slots[ip[0].a] = slots[ip[0].b];
            ip += 1;
            continue :sw ip[0].op;
        },
        .copy_many => {
            const i = ip[0];
            @memmove(slots[i.a..][0..i.c], slots[i.b..][0..i.c]);
            ip += 1;
            continue :sw ip[0].op;
        },
        .constant => {
            slots[ip[0].a] = ip[0].wide();
            ip += 1;
            continue :sw ip[0].op;
        },
        .select => {
            slots[ip[0].a] = if (low(slots[ip[0].x]) != 0) slots[ip[0].b] else slots[ip[0].c];
            ip += 1;
            continue :sw ip[0].op;
        },
        .jump => {
            ip = jump(ip);
            continue :sw ip[0].op;
        },
        .jump_if => {
            ip = if (low(slots[ip[0].a]) != 0) jump(ip) else ip + 1;
            continue :sw ip[0].op;
        },
        .jump_unless => {
            ip = if (low(slots[ip[0].a]) == 0) jump(ip) else ip + 1;
            continue :sw ip[0].op;
        },
        .jump_table => {
            ip += 1 + @as(usize, @min(low(slots[ip[0].a]), ip[0].x));
            ip = jump(ip);
            continue :sw ip[0].op;
        },
        .ret => {
            const i = ip[0];
            switch (i.c) {
                0 => {},
                1 => slots[0] = slots[i.b],
                else => @memmove(slots[0..i.c], slots[i.b..][0..i.c]),
            }
            if (depth == first_depth) return;
            depth -= 1;
            const f = &state.frames[depth];
            ip = f.next;
            slots = f.slots;
            body = f.body;
            if (f.instance != instance) instance = f.instance;
            // Growing in the callee may have changed the size.
            if (instance.memory) |m| {
                bytes = m.region.ptr;
                length = m.bytes().len;
            }
            continue :sw ip[0].op;
        },
        .call => {
            if (depth == state.frames.len) return error.StackOverflow;
            state.frames[depth] = .{ .next = ip + 1, .slots = slots, .body = body, .instance = instance };
            depth += 1;
            slots += ip[0].a;
            body = &instance.compiled.module.bodies[ip[0].x];
            try open(state, slots, body);
            ip = body.instructions.ptr;
            continue :sw ip[0].op;
        },
        .call_import => {
            callee = instance.functions[ip[0].x];
            continue :sw .invoke;
        },
        .call_indirect => {
            const i = ip[0];
            const elements = instance.tables[i.c].elements.items;
            const at = low(slots[i.b]);
            if (at >= elements.len) return error.TableOutOfBounds;
            if (elements[at] == 0) return error.BadIndirectCall;
            callee = @ptrFromInt(elements[at]);
            if (callee.type != i.x) return error.BadIndirectCall;
            continue :sw .invoke;
        },
        .invoke => {
            const arguments = slots + ip[0].a;
            switch (callee.kind) {
                .wasm => |w| {
                    if (depth == state.frames.len) return error.StackOverflow;
                    state.frames[depth] = .{ .next = ip + 1, .slots = slots, .body = body, .instance = instance };
                    depth += 1;
                    slots = arguments;
                    body = w.body;
                    try open(state, slots, body);
                    ip = body.instructions.ptr;
                    if (w.instance != instance) {
                        instance = w.instance;
                        length = 0;
                    }
                },
                .host => {
                    state.top = (slots - state.stack.ptr) + body.frame_size;
                    state.depth = depth;
                    try convert.callHost(vm, callee, arguments);
                    ip += 1;
                },
            }
            if (instance.memory) |m| {
                bytes = m.region.ptr;
                length = m.bytes().len;
            }
            continue :sw ip[0].op;
        },
        .@"unreachable" => return error.Unreachable,
        .global_get => {
            slots[ip[0].a] = instance.globals.ptr[ip[0].x].value;
            ip += 1;
            continue :sw ip[0].op;
        },
        .global_set => {
            instance.globals.ptr[ip[0].x].value = slots[ip[0].b];
            ip += 1;
            continue :sw ip[0].op;
        },
        .memory_size => {
            slots[ip[0].a] = instance.memory.?.pages;
            ip += 1;
            continue :sw ip[0].op;
        },
        .memory_grow => {
            const m = instance.memory.?;
            slots[ip[0].a] = m.grow(&vm.heap, low(slots[ip[0].b])) orelse std.math.maxInt(u32);
            length = m.bytes().len;
            ip += 1;
            continue :sw ip[0].op;
        },
        .memory_init => {
            const i = ip[0];
            const to, const from, const n = operands(slots, i);
            try initMemory(instance.memory.?, instance.data[i.x], to, from, n);
            ip += 1;
            continue :sw ip[0].op;
        },
        .data_drop => {
            instance.data[ip[0].x] = &.{};
            ip += 1;
            continue :sw ip[0].op;
        },
        .memory_copy => {
            const to, const from, const n = operands(slots, ip[0]);
            if (!within(length, to, n) or !within(length, from, n)) return error.OutOfBounds;
            @memmove(bytes[to..][0..n], bytes[from..][0..n]);
            ip += 1;
            continue :sw ip[0].op;
        },
        .memory_fill => {
            const to, const value, const n = operands(slots, ip[0]);
            if (!within(length, to, n)) return error.OutOfBounds;
            @memset(bytes[to..][0..n], @as(u8, @truncate(value)));
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_get => {
            const elements = instance.tables[ip[0].x].elements.items;
            const at = low(slots[ip[0].b]);
            if (at >= elements.len) return error.TableOutOfBounds;
            slots[ip[0].a] = elements[at];
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_set => {
            const elements = instance.tables[ip[0].x].elements.items;
            const at = low(slots[ip[0].a]);
            if (at >= elements.len) return error.TableOutOfBounds;
            elements[at] = slots[ip[0].b];
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_size => {
            slots[ip[0].a] = instance.tables[ip[0].x].elements.items.len;
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_grow => {
            const i = ip[0];
            slots[i.a] = instance.tables[i.x].grow(&vm.heap, low(slots[i.c]), slots[i.b]) orelse std.math.maxInt(u32);
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_fill => {
            const i = ip[0];
            const elements = instance.tables[i.x].elements.items;
            const to, _, const n = operands(slots, i);
            if (!within(elements.len, to, n)) return error.TableOutOfBounds;
            @memset(elements[to..][0..n], slots[i.b]);
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_copy => {
            const i = ip[0];
            const target = instance.tables[i.x].elements.items;
            const source = instance.tables[i.y].elements.items;
            const to, const from, const n = operands(slots, i);
            if (!within(target.len, to, n) or !within(source.len, from, n)) return error.TableOutOfBounds;
            @memmove(target[to..][0..n], source[from..][0..n]);
            ip += 1;
            continue :sw ip[0].op;
        },
        .table_init => {
            const i = ip[0];
            const to, const from, const n = operands(slots, i);
            try initTable(instance.tables[i.y], instance.elements[i.x], to, from, n);
            ip += 1;
            continue :sw ip[0].op;
        },
        .elem_drop => {
            instance.dropElements(vm.gpa, ip[0].x);
            ip += 1;
            continue :sw ip[0].op;
        },
        .ref_func => {
            slots[ip[0].a] = @intFromPtr(instance.functions[ip[0].x]);
            ip += 1;
            continue :sw ip[0].op;
        },
        inline else => |op| {
            switch (comptime code.describe(op)) {
                .special => comptime unreachable,
                .access => |a| {
                    const Stored = a.Stored();
                    const size = @sizeOf(Stored);
                    const address = @as(u64, low(slots[if (a.isStore()) ip[0].a else ip[0].b])) + ip[0].x;
                    if (address + size > length) {
                        @branchHint(.unlikely);
                        return error.OutOfBounds;
                    }
                    const cell: *align(1) Stored = @ptrCast(bytes + address);
                    if (comptime a.isStore()) {
                        cell.* = @truncate(slots[ip[0].b]);
                    } else if (@typeInfo(Stored).int.signedness == .signed) {
                        const wide: i64 = cell.*;
                        slots[ip[0].a] = if (a.valueType() == .i32) low(@bitCast(wide)) else @bitCast(wide);
                    } else slots[ip[0].a] = cell.*;
                },
                .numeric => |d| {
                    const n, const form = d;
                    const s = comptime n.signature();
                    switch (form) {
                        .plain => slots[ip[0].a] = if (s.binary)
                            try numeric.binary(n, slots[ip[0].b], slots[ip[0].c])
                        else
                            try numeric.unary(n, slots[ip[0].b]),
                        .constant => if (s.binary) {
                            slots[ip[0].a] = try numeric.binary(n, slots[ip[0].b], ip[0].wide());
                        } else unreachable,
                        .jump, .jump_constant => if (comptime n.isIntCompare()) {
                            const y = if (form == .jump) slots[ip[0].b] else if (s.operand == .i32) ip[0].y else extend(ip[0].y);
                            ip = if (try numeric.binary(n, slots[ip[0].a], y) != 0) jump(ip) else ip + 1;
                            continue :sw ip[0].op;
                        } else unreachable,
                    }
                },
            }
            ip += 1;
            continue :sw ip[0].op;
        },
    }
}

inline fn extend(v: u32) u64 {
    return @bitCast(@as(i64, @as(i32, @bitCast(v))));
}

inline fn jump(ip: [*]const Instruction) [*]const Instruction {
    const distance: isize = @as(i32, @bitCast(ip[0].x));
    return @ptrFromInt(@intFromPtr(ip) +% @as(usize, @bitCast(distance * @sizeOf(Instruction))));
}

inline fn operands(slots: [*]u64, i: Instruction) struct { u32, u32, u32 } {
    return .{ low(slots[i.a]), low(slots[i.b]), low(slots[i.c]) };
}

pub fn initMemory(m: *Memory, data: []const u8, to: u32, from: u32, n: u32) Trap!void {
    const bytes = m.bytes();
    if (!within(bytes.len, to, n)) return error.OutOfBounds;
    if (!within(data.len, from, n)) return error.OutOfBounds;
    @memcpy(bytes[to..][0..n], data[from..][0..n]);
}

pub fn initTable(t: *store.Table, elements: []const u64, to: u32, from: u32, n: u32) Trap!void {
    if (!within(t.elements.items.len, to, n)) return error.TableOutOfBounds;
    if (!within(elements.len, from, n)) return error.ElementOutOfBounds;
    @memcpy(t.elements.items[to..][0..n], elements[from..][0..n]);
}
