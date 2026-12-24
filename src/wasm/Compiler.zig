//! Validates function bodies and translates them to register instructions in one pass.
//! Every operand has a slot of its own in the frame, but locals and constants are only copied there
//! when something needs them to be: a branch, a call, or a write to the local.
const std = @import("std");
const Allocator = std.mem.Allocator;
const code = @import("code.zig");
const ValType = code.ValType;
const FuncType = code.FuncType;
const Instruction = code.Instruction;
const Numeric = code.Numeric;
const Access = code.Access;
const Module = @import("Module.zig");
const Reader = @import("Reader.zig");
const Types = @import("Types.zig");

const Compiler = @This();
const Error = Reader.Error;

gpa: Allocator,
module: *const Module,
types: *const Types,
r: *Reader,
index: usize = 0,
locals: std.ArrayList(ValType) = .empty,
stack: std.ArrayList(Operand) = .empty,
blocks: std.ArrayList(Block) = .empty,
out: std.ArrayList(Instruction) = .empty,
max_height: usize = 0,
/// How many operands still stand for a local.
borrowed: usize = 0,
/// Instructions before this one may be jumped over, so must stay as they are.
barrier: usize = 0,
/// Whether the current position can be reached. Nothing is emitted where it cannot.
live: bool = true,

const Operand = struct {
    type: ValType,
    at: At,

    const At = union(enum) { slot, local: u16, constant: u64 };
};

const none = std.math.maxInt(u32);

const Block = struct {
    kind: enum { function, block, loop, @"if", @"else" },
    params: []const ValType,
    results: []const ValType,
    height: usize,
    /// Where a loop starts
    start: u32,
    /// The last of the jumps to the end, which link to one another through x
    jumps: u32 = none,
    /// The jump to else
    otherwise: u32 = none,
    /// The rest of the block is unreachable, and the stack has whatever is asked of it.
    polymorphic: bool = false,
    was_live: bool,

    fn labelTypes(b: *const Block) []const ValType {
        return if (b.kind == .loop) b.params else b.results;
    }
};

pub fn deinit(c: *Compiler) void {
    c.locals.deinit(c.gpa);
    c.stack.deinit(c.gpa);
    c.blocks.deinit(c.gpa);
    c.out.deinit(c.gpa);
}

fn fail(c: *Compiler, comptime format: []const u8, args: anytype) Error {
    return c.r.fail("Compiling function #{d} failed: " ++ format, .{c.index} ++ args);
}

pub fn compile(c: *Compiler, arena: Allocator, f: FuncType) Error!code.Code {
    c.locals.clearRetainingCapacity();
    c.stack.clearRetainingCapacity();
    c.blocks.clearRetainingCapacity();
    c.out.clearRetainingCapacity();
    c.max_height = 0;
    c.borrowed = 0;
    c.barrier = 0;
    c.live = true;
    try c.locals.appendSlice(c.gpa, f.params);
    var total: u64 = f.params.len;
    for (0..try c.r.u32leb()) |_| {
        const n = try c.r.u32leb();
        total += n;
        if (total > 50_000) return c.fail("local count too large", .{});
        try c.locals.appendNTimes(c.gpa, try c.r.valueType(), n);
    }
    try c.blocks.append(c.gpa, .{ .kind = .function, .params = &.{}, .results = f.results, .height = 0, .start = 0, .was_live = true });
    while (c.blocks.items.len > 0) try c.instruction();
    return .{
        .instructions = try arena.dupe(Instruction, c.out.items),
        .param_count = @intCast(f.params.len),
        .local_count = @intCast(c.locals.items.len),
        .frame_size = @intCast(@max(c.locals.items.len + c.max_height, f.results.len)),
    };
}

fn emit(c: *Compiler, i: Instruction) Error!void {
    if (c.live) try c.out.append(c.gpa, i);
}

fn slotOf(c: *const Compiler, position: usize) u16 {
    return @intCast(c.locals.items.len + position);
}

fn here(c: *const Compiler) usize {
    return c.stack.items.len;
}

fn block(c: *Compiler) *Block {
    return &c.blocks.items[c.blocks.items.len - 1];
}

fn push(c: *Compiler, t: ValType, at: Operand.At) Error!void {
    if (c.locals.items.len + c.here() >= std.math.maxInt(u16)) return c.fail("function needs too many locals and operands", .{});
    if (at == .local) c.borrowed += 1;
    try c.stack.append(c.gpa, .{ .type = t, .at = at });
    c.max_height = @max(c.max_height, c.here());
}

/// Pushes an operand that lives in its own slot, which is returned.
fn result(c: *Compiler, t: ValType) Error!u16 {
    try c.push(t, .slot);
    return c.slotOf(c.here() - 1);
}

fn pushAll(c: *Compiler, types: []const ValType) Error!void {
    for (types) |t| try c.push(t, .slot);
}

fn popAny(c: *Compiler) Error!Operand {
    const b = c.block();
    if (c.here() == b.height) {
        if (b.polymorphic) return .{ .type = .bottom, .at = .slot };
        return c.fail("not enough arguments on the stack", .{});
    }
    const v = c.stack.pop().?;
    if (v.at == .local) c.borrowed -= 1;
    return v;
}

fn pop(c: *Compiler, wanted: ValType) Error!Operand {
    const v = try c.popAny();
    if (v.type != wanted and v.type != .bottom and wanted != .bottom) return c.fail("expected type {t}, found {t}", .{ wanted, v.type });
    return v;
}

fn popAll(c: *Compiler, types: []const ValType) Error!void {
    var i = types.len;
    while (i > 0) {
        i -= 1;
        _ = try c.pop(types[i]);
    }
}

/// The slot to read an operand from that was just popped off the given position.
fn read(c: *Compiler, v: Operand, position: usize) Error!u16 {
    switch (v.at) {
        .slot => return c.slotOf(position),
        .local => |n| return n,
        .constant => |k| {
            try c.load(c.slotOf(position), k);
            return c.slotOf(position);
        },
    }
}

fn popRead(c: *Compiler, wanted: ValType) Error!u16 {
    const v = try c.pop(wanted);
    return c.read(v, c.here());
}

/// Pops the three operands of an instruction, given first to last.
fn popThree(c: *Compiler, types: [3]ValType) Error![3]u16 {
    const z = try c.pop(types[2]);
    const at = c.here();
    const y = try c.pop(types[1]);
    const between = c.here();
    const x = try c.pop(types[0]);
    return .{ try c.read(x, c.here()), try c.read(y, between), try c.read(z, at) };
}

fn load(c: *Compiler, slot: u16, k: u64) Error!void {
    var i: Instruction = .{ .op = .constant, .a = slot };
    i.setWide(k);
    try c.emit(i);
}

/// Copies an operand still on the stack to its own slot.
fn settle(c: *Compiler, position: usize) Error!void {
    if (!c.live) return;
    const v = &c.stack.items[position];
    switch (v.at) {
        .slot => return,
        .local => |n| {
            try c.emit(.{ .op = .copy, .a = c.slotOf(position), .b = n });
            c.borrowed -= 1;
        },
        .constant => |k| try c.load(c.slotOf(position), k),
    }
    v.at = .slot;
}

fn settleTop(c: *Compiler, count: usize) Error!void {
    for (c.here() -| count..c.here()) |i| try c.settle(i);
}

fn settleLocals(c: *Compiler) Error!void {
    if (c.borrowed == 0) return;
    for (c.stack.items, 0..) |v, i| if (v.at == .local) try c.settle(i);
}

/// The last instruction, if it does nothing but put a value into the slot.
fn producer(c: *Compiler, slot: u16) ?*Instruction {
    if (!c.live or c.out.items.len <= c.barrier) return null;
    const i = &c.out.items[c.out.items.len - 1];
    if (i.a != slot) return null;
    return switch (code.describe(i.op)) {
        .special => switch (i.op) {
            .copy, .constant, .select, .global_get, .memory_size, .memory_grow, .table_get, .table_size, .table_grow, .ref_func => i,
            else => null,
        },
        .access => |a| if (a.isStore()) null else i,
        .numeric => |n| if (n[1] == .plain or n[1] == .constant) i else null,
    };
}

fn writeLocal(c: *Compiler, n: u32, keep: bool) Error!void {
    if (n >= c.locals.items.len) return c.fail("invalid local index: {d}", .{n});
    const local: u16 = @intCast(n);
    const t = c.locals.items[n];
    const v = try c.pop(t);
    const slot = c.slotOf(c.here());
    if (c.borrowed > 0) for (c.stack.items, 0..) |x, i| if (x.at == .local and x.at.local == local) try c.settle(i);
    switch (v.at) {
        .slot => if (c.producer(slot)) |i| {
            i.a = local;
        } else try c.emit(.{ .op = .copy, .a = local, .b = slot }),
        .local => |from| if (from != local) try c.emit(.{ .op = .copy, .a = local, .b = from }),
        .constant => |k| try c.load(local, k),
    }
    if (keep) try c.push(t, if (v.at == .constant) v.at else .{ .local = local });
}

fn numeric(c: *Compiler, n: Numeric) Error!void {
    const s = n.signature();
    if (!s.binary) {
        const v = try c.pop(s.operand);
        const slot = c.slotOf(c.here());
        if (n == .i32_eqz and v.at == .slot) if (c.producer(slot)) |i| switch (code.describe(i.op)) {
            .numeric => |last| if (last[0].isIntCompare()) {
                i.op = code.numericOp(last[0].inverse(), last[1]);
                return c.push(.i32, .slot);
            },
            else => {},
        };
        const from = try c.read(v, c.here());
        try c.emit(.{ .op = code.numericOp(n, .plain), .a = slot, .b = from });
        return c.push(s.result, .slot);
    }
    var y = try c.pop(s.operand);
    const at = c.here();
    const x = try c.pop(s.operand);
    if (x.at == .constant and y.at != .constant and n.isCommutative()) {
        // The other operand's slot is not this one's, so it has to say where it is.
        const from = try c.read(y, at);
        y = x;
        return c.binary(n, s.result, from, y, at);
    }
    return c.binary(n, s.result, try c.read(x, c.here()), y, at);
}

fn binary(c: *Compiler, n: Numeric, t: ValType, from: u16, y: Operand, position: usize) Error!void {
    const slot = c.slotOf(c.here());
    var i: Instruction = .{ .op = code.numericOp(n, .plain), .a = slot, .b = from };
    if (y.at == .constant) {
        i.op = code.numericOp(n, .constant);
        i.setWide(y.at.constant);
    } else i.c = try c.read(y, position);
    try c.emit(i);
    return c.push(t, .slot);
}

/// Pops a condition and returns a jump that is taken if it is, or is not, zero.
/// A comparison that was only made for it becomes part of the jump.
fn popCondition(c: *Compiler, wanted: bool) Error!Instruction {
    const v = try c.pop(.i32);
    const slot = c.slotOf(c.here());
    if (v.at == .slot) if (c.producer(slot)) |last| switch (code.describe(last.op)) {
        .numeric => |d| {
            const n, const form = d;
            if (n == .i32_eqz) {
                const i = c.out.pop().?;
                return .{ .op = if (wanted) .jump_unless else .jump_if, .a = i.b };
            }
            const compare = if (n == .i64_eqz) .i64_eq else n;
            if (compare.isIntCompare()) if (jumpConstant(n, form, last)) |k| {
                const i = c.out.pop().?;
                const has_constant = form == .constant or n == .i64_eqz;
                return .{
                    .op = code.numericOp(if (wanted) compare else compare.inverse(), if (has_constant) .jump_constant else .jump),
                    .a = i.b,
                    .b = i.c,
                    .y = k,
                };
            };
        },
        else => {},
    };
    return .{ .op = if (wanted) .jump_if else .jump_unless, .a = try c.read(v, c.here()) };
}

/// Jumps have room for 32 bits, which are sign-extended.
fn jumpConstant(n: Numeric, form: code.Form, i: *const Instruction) ?u32 {
    if (form == .plain) return 0;
    if (n.signature().operand == .i32) return i.x;
    const k: i64 = @bitCast(i.wide());
    return if (std.math.cast(i32, k)) |small| @bitCast(small) else null;
}

fn jumpTo(c: *Compiler, jump: Instruction, target: *Block) Error!void {
    if (!c.live) return;
    var i = jump;
    const at: u32 = @intCast(c.out.items.len);
    if (target.kind == .loop) {
        i.x = target.start -% at;
    } else {
        i.x = target.jumps;
        target.jumps = at;
    }
    try c.emit(i);
}

/// Makes a list of jumps lead here.
fn land(c: *Compiler, jumps: u32) void {
    const at: u32 = @intCast(c.out.items.len);
    var i = jumps;
    while (i != none) {
        const next = c.out.items[i].x;
        c.out.items[i].x = at -% i;
        i = next;
    }
    c.barrier = at;
}

fn label(c: *Compiler) Error!*Block {
    const depth = try c.r.u32leb();
    if (depth >= c.blocks.items.len) return c.fail("invalid branch depth: {d}", .{depth});
    return &c.blocks.items[c.blocks.items.len - 1 - depth];
}

fn stop(c: *Compiler) void {
    const b = c.block();
    c.truncate(b.height);
    b.polymorphic = true;
    c.live = false;
}

fn truncate(c: *Compiler, height: usize) void {
    for (c.stack.items[height..]) |v| c.borrowed -= @intFromBool(v.at == .local);
    c.stack.shrinkRetainingCapacity(height);
}

/// Checks the operands a branch takes along, which stay on the stack.
fn checkTop(c: *Compiler, types: []const ValType) Error!void {
    const b = c.block();
    for (0..types.len) |i| {
        const wanted = types[types.len - 1 - i];
        if (c.here() - b.height <= i) {
            if (b.polymorphic) return;
            return c.fail("expected {d} elements on the stack for branch, found {d}", .{ types.len, c.here() - b.height });
        }
        const found = c.stack.items[c.here() - 1 - i].type;
        if (found != wanted and found != .bottom) return c.fail("expected type {t} for branch, found {t}", .{ wanted, found });
    }
}

/// Moves the top operands to where the target expects them, from their own slots.
fn carry(c: *Compiler, target: *const Block, count: usize) Error!void {
    if (!c.live or count == 0 or c.here() - count == target.height) return;
    const from = c.slotOf(c.here() - count);
    const to = c.slotOf(target.height);
    try c.emit(if (count == 1) .{ .op = .copy, .a = to, .b = from } else .{ .op = .copy_many, .a = to, .b = from, .c = @intCast(count) });
}

fn branch(c: *Compiler, target: *Block) Error!void {
    const types = target.labelTypes();
    try c.checkTop(types);
    if (c.live) {
        if (types.len == 1) {
            const v = c.stack.items[c.here() - 1];
            const to = c.slotOf(target.height);
            switch (v.at) {
                .slot => {
                    const from = c.slotOf(c.here() - 1);
                    if (from != to) if (c.producer(from)) |i| {
                        i.a = to;
                    } else try c.emit(.{ .op = .copy, .a = to, .b = from });
                },
                .local => |n| try c.emit(.{ .op = .copy, .a = to, .b = n }),
                .constant => |k| try c.load(to, k),
            }
        } else {
            try c.settleTop(types.len);
            try c.carry(target, types.len);
        }
        try c.jumpTo(.{ .op = .jump }, target);
    }
    c.stop();
}

fn branchIf(c: *Compiler, target: *Block) Error!void {
    const types = target.labelTypes();
    const taken = try c.popCondition(true);
    try c.checkTop(types);
    try c.settleTop(types.len);
    if (types.len == 0 or !c.live or c.here() - types.len == target.height) {
        try c.jumpTo(taken, target);
    } else {
        const at = c.out.items.len;
        var skip = taken;
        skip.op = switch (code.describe(taken.op)) {
            .numeric => |n| code.numericOp(n[0].inverse(), n[1]),
            else => if (taken.op == .jump_if) .jump_unless else .jump_if,
        };
        try c.emit(skip);
        try c.carry(target, types.len);
        try c.jumpTo(.{ .op = .jump }, target);
        c.out.items[at].x = none;
        c.land(@intCast(at));
    }
    // What stays on the stack now has the types of the label.
    if (c.block().polymorphic) {
        try c.popAll(types);
        try c.pushAll(types);
    }
}

fn branchTable(c: *Compiler) Error!void {
    const count = try c.r.u32leb();
    if (count > c.r.bytes.len - c.r.at) return c.fail("invalid table count: {d}", .{count});
    const v = try c.pop(.i32);
    const from = try c.read(v, c.here());
    // Settling the operands cannot touch the index, which is above them or in a local.
    const first = c.r.at;
    const arity = blk: {
        var last: usize = 0;
        for (0..count + 1) |_| last = (try c.label()).labelTypes().len;
        break :blk last;
    };
    c.r.at = first;
    try c.settleTop(@min(arity, c.here() - c.block().height));
    try c.emit(.{ .op = .jump_table, .a = from, .x = count });
    const jumps = c.out.items.len;
    for (0..count + 1) |_| try c.emit(.{ .op = .jump, .x = none });
    for (0..count + 1) |i| {
        const target = try c.label();
        const types = target.labelTypes();
        if (types.len != arity) return c.fail("br_table: label arity inconsistent with previous {d}", .{arity});
        try c.checkTop(types);
        if (!c.live) continue;
        if (arity == 0 or c.here() - arity == target.height) {
            const jump = &c.out.items[jumps + i];
            const at: u32 = @intCast(jumps + i);
            if (target.kind == .loop) {
                jump.x = target.start -% at;
            } else {
                jump.x = target.jumps;
                target.jumps = at;
            }
            continue;
        }
        c.land(@intCast(jumps + i));
        try c.carry(target, arity);
        try c.jumpTo(.{ .op = .jump }, target);
    }
    c.stop();
}

fn blockType(c: *Compiler) Error!FuncType {
    const b = if (c.r.at < c.r.bytes.len) c.r.bytes[c.r.at] else 0;
    if (b == 0x40) {
        c.r.at += 1;
        return .{ .params = &.{}, .results = &.{} };
    }
    if (b & 0xC0 == 0x40) {
        const t = try c.r.valueType();
        return .{ .params = &.{}, .results = t.only() };
    }
    const i = try c.r.leb(true, 33);
    if (i < 0 or i >= c.module.types.len) return c.fail("block type index {d} is not a signature definition", .{i});
    return c.types.get(c.module.types[@intCast(i)]);
}

fn enter(c: *Compiler, kind: @FieldType(Block, "kind"), t: FuncType, jump_past: u32) Error!void {
    try c.popAll(t.params);
    const height = c.here();
    try c.pushAll(t.params);
    if (kind == .loop) c.barrier = c.out.items.len;
    try c.blocks.append(c.gpa, .{
        .kind = kind,
        .params = t.params,
        .results = t.results,
        .height = height,
        .start = @intCast(c.out.items.len),
        .otherwise = jump_past,
        .was_live = c.live,
    });
}

/// Checks that exactly the results are left at the end of a block, and puts them where jumps to it do.
fn finish(c: *Compiler) Error!void {
    const b = c.block();
    try c.settleTop(@min(b.results.len, c.here() - b.height));
    try c.popAll(b.results);
    if (c.here() != b.height) return c.fail("expected {d} elements on the stack for fallthru, found {d}", .{ b.results.len, b.results.len + c.here() - b.height });
}

fn otherwise(c: *Compiler) Error!void {
    const b = c.block();
    if (b.kind != .@"if") return c.fail("else does not match an if", .{});
    try c.finish();
    try c.jumpTo(.{ .op = .jump }, b);
    c.live = b.was_live;
    if (c.live) c.land(b.otherwise);
    b.kind = .@"else";
    b.otherwise = none;
    b.polymorphic = false;
    try c.pushAll(b.params);
}

fn end(c: *Compiler) Error!void {
    if (c.block().kind == .@"if") {
        if (!std.mem.eql(ValType, c.block().params, c.block().results)) return c.fail("type error in fallthru: if without else must not change the stack", .{});
        try c.finish();
        if (c.block().otherwise != none) {
            c.land(c.block().otherwise);
            c.live = true;
        }
    } else try c.finish();
    const b = c.blocks.pop().?;
    if (b.jumps != none) {
        c.land(b.jumps);
        c.live = true;
    }
    try c.pushAll(b.results);
    if (b.kind == .function) try c.emit(.{ .op = .ret, .b = c.slotOf(0), .c = @intCast(b.results.len) });
}

fn returnNow(c: *Compiler) Error!void {
    const results = c.blocks.items[0].results;
    try c.checkTop(results);
    if (c.live) {
        var from = c.slotOf(c.here() - results.len);
        if (results.len == 1 and c.stack.items[c.here() - 1].at == .local) {
            from = c.stack.items[c.here() - 1].at.local;
        } else try c.settleTop(results.len);
        try c.emit(.{ .op = .ret, .b = from, .c = @intCast(results.len) });
    }
    c.stop();
}

fn callAny(c: *Compiler, t: FuncType, call: Instruction) Error!void {
    try c.settleTop(@min(t.params.len, c.here() - c.block().height));
    try c.popAll(t.params);
    var i = call;
    i.a = c.slotOf(c.here());
    try c.emit(i);
    try c.pushAll(t.results);
    if (c.live) c.barrier = c.out.items.len;
}

fn memory(c: *Compiler) Error!void {
    if (try c.r.byte() != 0) return c.fail("invalid memory index, expected 0", .{});
    return c.needMemory();
}

fn needMemory(c: *Compiler) Error!void {
    if (c.module.memories.len == 0) return c.fail("memory index 0 exceeds number of declared memories (0)", .{});
}

fn table(c: *Compiler) Error!u16 {
    const i = try c.r.u32leb();
    if (i >= c.module.tables.len) return c.fail("table index: {d} out of bounds", .{i});
    return std.math.cast(u16, i) orelse c.fail("too many tables", .{});
}

fn tableElement(c: *const Compiler, i: u16) ValType {
    return c.module.tables[i].element;
}

fn access(c: *Compiler, a: Access) Error!void {
    try c.needMemory();
    const alignment = try c.r.u32leb();
    if (alignment > std.math.log2_int(u32, a.size())) return c.fail("invalid alignment; expected maximum alignment is {d}, actual alignment is {d}", .{ std.math.log2_int(u32, a.size()), alignment });
    const offset = try c.r.u32leb();
    if (a.isStore()) {
        const v = try c.pop(a.valueType());
        const at = c.here();
        const address = try c.pop(.i32);
        const base = try c.read(address, c.here());
        return c.emit(.{ .op = code.accessOp(a), .a = base, .b = try c.read(v, at), .x = offset });
    }
    const base = try c.popRead(.i32);
    try c.emit(.{ .op = code.accessOp(a), .a = try c.result(a.valueType()), .b = base, .x = offset });
}

fn select(c: *Compiler, given: ?ValType) Error!void {
    const condition = try c.pop(.i32);
    const top = c.here();
    const y = try c.pop(given orelse .bottom);
    const between = c.here();
    const x = try c.pop(given orelse .bottom);
    if (given == null) {
        if (x.type.isReference() or y.type.isReference()) return c.fail("select without type is restricted to number and simd types", .{});
        if (x.type != y.type and x.type != .bottom and y.type != .bottom) return c.fail("select: expected type {t}, found {t}", .{ x.type, y.type });
    }
    const first = try c.read(x, c.here());
    const second = try c.read(y, between);
    const by = try c.read(condition, top);
    const t = given orelse if (x.type == .bottom) y.type else x.type;
    try c.emit(.{ .op = .select, .a = try c.result(t), .b = first, .c = second, .x = by });
}

fn global(c: *Compiler) Error!struct { u32, Module.GlobalType } {
    const i = try c.r.u32leb();
    if (i >= c.module.globals.len) return c.fail("Invalid global index: {d}", .{i});
    return .{ i, c.module.globals[i] };
}

fn dataSegment(c: *Compiler) Error!u32 {
    const i = try c.r.u32leb();
    const n = c.module.data_count orelse return c.fail("data count section required", .{});
    if (i >= n) return c.fail("invalid data segment index: {d}", .{i});
    return i;
}

fn elementSegment(c: *Compiler) Error!u32 {
    const i = try c.r.u32leb();
    if (i >= c.module.elements.len) return c.fail("invalid element segment index: {d}", .{i});
    return i;
}

fn instruction(c: *Compiler) Error!void {
    const op = try c.r.byte();
    switch (op) {
        0x00 => {
            try c.emit(.{ .op = .@"unreachable" });
            c.stop();
        },
        0x01 => {},
        0x02, 0x03 => {
            const t = try c.blockType();
            try c.settleLocals();
            try c.settleTop(@min(t.params.len, c.here() - c.block().height));
            try c.enter(if (op == 0x02) .block else .loop, t, none);
        },
        0x04 => {
            const t = try c.blockType();
            var jump = try c.popCondition(false);
            try c.settleLocals();
            try c.settleTop(@min(t.params.len, c.here() - c.block().height));
            jump.x = none;
            const at: u32 = @intCast(c.out.items.len);
            try c.emit(jump);
            try c.enter(.@"if", t, if (c.live) at else none);
        },
        0x05 => try c.otherwise(),
        0x0B => try c.end(),
        0x0C => try c.branch(try c.label()),
        0x0D => try c.branchIf(try c.label()),
        0x0E => try c.branchTable(),
        0x0F => try c.returnNow(),
        0x10 => {
            const i = try c.r.u32leb();
            if (i >= c.module.functions.len) return c.fail("function index #{d} is out of bounds", .{i});
            const t = c.types.get(c.module.functions[i]);
            const imported = c.module.imported.functions;
            try c.callAny(t, if (i < imported) .{ .op = .call_import, .x = i } else .{ .op = .call, .x = i - imported });
        },
        0x11 => {
            const i = try c.r.u32leb();
            if (i >= c.module.types.len) return c.fail("invalid signature index: #{d}", .{i});
            const t = try c.table();
            if (c.tableElement(t) != .funcref) return c.fail("call_indirect: immediate table #{d} is not of function type", .{t});
            const by = try c.pop(.i32);
            // The index is in the first slot after the arguments, or in a local.
            const from = try c.read(by, c.here());
            try c.callAny(c.types.get(c.module.types[i]), .{ .op = .call_indirect, .b = from, .c = t, .x = c.module.types[i] });
        },
        0x1A => _ = try c.popAny(),
        0x1B => try c.select(null),
        0x1C => {
            if (try c.r.u32leb() != 1) return c.fail("invalid number of types, select accepts exactly one type", .{});
            try c.select(try c.r.valueType());
        },
        0x20 => {
            const n = try c.r.u32leb();
            if (n >= c.locals.items.len) return c.fail("invalid local index: {d}", .{n});
            try c.push(c.locals.items[n], .{ .local = @intCast(n) });
        },
        0x21 => try c.writeLocal(try c.r.u32leb(), false),
        0x22 => try c.writeLocal(try c.r.u32leb(), true),
        0x23 => {
            const i, const g = try c.global();
            try c.emit(.{ .op = .global_get, .a = try c.result(g.type), .x = i });
        },
        0x24 => {
            const i, const g = try c.global();
            if (!g.mutable) return c.fail("immutable global #{d} cannot be assigned", .{i});
            try c.emit(.{ .op = .global_set, .b = try c.popRead(g.type), .x = i });
        },
        0x25 => {
            const t = try c.table();
            const at = try c.popRead(.i32);
            try c.emit(.{ .op = .table_get, .a = try c.result(c.tableElement(t)), .b = at, .x = t });
        },
        0x26 => {
            const t = try c.table();
            const v = try c.pop(c.tableElement(t));
            const top = c.here();
            const at = try c.popRead(.i32);
            try c.emit(.{ .op = .table_set, .a = at, .b = try c.read(v, top), .x = t });
        },
        0x28...0x3E => try c.access(@fromBackingInt(@intCast(op))),
        0x3F => {
            try c.memory();
            try c.emit(.{ .op = .memory_size, .a = try c.result(.i32) });
        },
        0x40 => {
            try c.memory();
            const n = try c.popRead(.i32);
            try c.emit(.{ .op = .memory_grow, .a = try c.result(.i32), .b = n });
        },
        0x41 => try c.push(.i32, .{ .constant = @as(u32, @bitCast(try c.r.i32leb())) }),
        0x42 => try c.push(.i64, .{ .constant = @bitCast(try c.r.i64leb()) }),
        0x43 => try c.push(.f32, .{ .constant = try c.r.fixed(u32) }),
        0x44 => try c.push(.f64, .{ .constant = try c.r.fixed(u64) }),
        0x45...0xC4 => try c.numeric(@fromBackingInt(@intCast(op))),
        0xD0 => {
            const t = try c.r.valueType();
            if (!t.isReference()) return c.fail("invalid reference type", .{});
            try c.push(t, .{ .constant = Module.nullOf(t) });
        },
        0xD1 => {
            const v = try c.popAny();
            if (!v.type.isReference() and v.type != .bottom) return c.fail("ref.is_null: expected reference type, found {t}", .{v.type});
            const from = try c.read(v, c.here());
            var i: Instruction = .{ .op = code.numericOp(.i64_eq, .constant), .a = try c.result(.i32), .b = from };
            i.setWide(Module.nullOf(v.type));
            try c.emit(i);
        },
        0xD2 => {
            const i = try c.r.u32leb();
            if (i >= c.module.functions.len) return c.fail("function index #{d} is out of bounds", .{i});
            if (!c.module.declared.isSet(i)) return c.fail("undeclared reference to function #{d}", .{i});
            try c.emit(.{ .op = .ref_func, .a = try c.result(.funcref), .x = i });
        },
        0xFC => try c.prefixed(),
        0xFD => return c.fail("SIMD is not supported", .{}),
        else => return c.fail("invalid opcode 0x{x}", .{op}),
    }
}

fn prefixed(c: *Compiler) Error!void {
    const op = try c.r.u32leb();
    const i32_three: [3]ValType = @splat(.i32);
    switch (op) {
        0...7 => try c.numeric(@fromBackingInt(@intCast(@backingInt(Numeric.i32_trunc_sat_f32_s) + op))),
        8 => {
            const segment = try c.dataSegment();
            try c.memory();
            const s = try c.popThree(i32_three);
            try c.emit(.{ .op = .memory_init, .a = s[0], .b = s[1], .c = s[2], .x = segment });
        },
        9 => try c.emit(.{ .op = .data_drop, .x = try c.dataSegment() }),
        10, 11 => {
            try c.memory();
            if (op == 10) try c.memory();
            const s = try c.popThree(i32_three);
            try c.emit(.{ .op = if (op == 10) .memory_copy else .memory_fill, .a = s[0], .b = s[1], .c = s[2] });
        },
        12 => {
            const segment = try c.elementSegment();
            const t = try c.table();
            if (c.tableElement(t) != c.module.elements[segment].type) return c.fail("table.init: type mismatch between table and segment", .{});
            const s = try c.popThree(i32_three);
            try c.emit(.{ .op = .table_init, .a = s[0], .b = s[1], .c = s[2], .x = segment, .y = t });
        },
        13 => try c.emit(.{ .op = .elem_drop, .x = try c.elementSegment() }),
        14 => {
            const to = try c.table();
            const from = try c.table();
            if (c.tableElement(to) != c.tableElement(from)) return c.fail("table.copy: type mismatch between tables", .{});
            const s = try c.popThree(i32_three);
            try c.emit(.{ .op = .table_copy, .a = s[0], .b = s[1], .c = s[2], .x = to, .y = from });
        },
        15 => {
            const t = try c.table();
            const n = try c.pop(.i32);
            const top = c.here();
            const v = try c.popRead(c.tableElement(t));
            const by = try c.read(n, top);
            try c.emit(.{ .op = .table_grow, .a = try c.result(.i32), .b = v, .c = by, .x = t });
        },
        16 => {
            const t = try c.table();
            try c.emit(.{ .op = .table_size, .a = try c.result(.i32), .x = t });
        },
        17 => {
            const t = try c.table();
            const s = try c.popThree(.{ .i32, c.tableElement(t), .i32 });
            try c.emit(.{ .op = .table_fill, .a = s[0], .b = s[1], .c = s[2], .x = t });
        },
        else => return c.fail("invalid numeric opcode 0xfc{x:0>2}", .{op}),
    }
}
