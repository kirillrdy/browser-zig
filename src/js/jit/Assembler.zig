const std = @import("std");
const Allocator = std.mem.Allocator;

const Assembler = @This();

gpa: Allocator,
code: std.ArrayList(u8) = .empty,
labels: std.ArrayList(u32) = .empty,
fixups: std.ArrayList(Fixup) = .empty,
externals: std.ArrayList(External) = .empty,

const Fixup = struct { at: u32, label: Label };
const External = struct { at: u32, target: usize };
pub const Label = enum(u32) { _ };
const unbound = std.math.maxInt(u32);

pub const Error = Allocator.Error;
pub const Reg = enum(u4) { rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8, r9, r10, r11, r12, r13, r14, r15 };
pub const Xmm = enum(u3) { xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7 };
pub const Size = enum { dword, qword };

pub const Alu = enum(u3) { add, or_, adc, sbb, and_, sub, xor, cmp };
pub const Shift = enum(u3) { shl = 4, shr = 5, sar = 7 };
pub const Condition = enum(u4) { overflow, no_overflow, below, above_equal, equal, not_equal, below_equal, above, sign, no_sign, parity, no_parity, less, greater_equal, less_equal, greater };
pub const Sse = enum(u8) { sqrt = 0x51, add = 0x58, mul = 0x59, sub = 0x5C, div = 0x5E };

pub const Mem = struct {
    base: Reg,
    index: ?Reg = null,
    scale: u2 = 0,
    disp: i32 = 0,
};

pub fn at(base: Reg, disp: usize) Mem {
    return .{ .base = base, .disp = @intCast(disp) };
}

pub fn deinit(a: *Assembler) void {
    a.code.deinit(a.gpa);
    a.labels.deinit(a.gpa);
    a.fixups.deinit(a.gpa);
    a.externals.deinit(a.gpa);
}

pub fn here(a: *const Assembler) u32 {
    return @intCast(a.code.items.len);
}

fn byte(a: *Assembler, b: u8) Error!void {
    try a.code.append(a.gpa, b);
}

fn bytes(a: *Assembler, list: []const u8) Error!void {
    try a.code.appendSlice(a.gpa, list);
}

fn dword(a: *Assembler, x: i32) Error!void {
    try a.bytes(&std.mem.toBytes(std.mem.nativeToLittle(i32, x)));
}

pub fn label(a: *Assembler) Error!Label {
    try a.labels.append(a.gpa, unbound);
    return @fromBackingInt(@intCast(a.labels.items.len - 1));
}

pub fn bind(a: *Assembler, l: Label) void {
    std.debug.assert(a.labels.items[@backingInt(l)] == unbound);
    a.labels.items[@backingInt(l)] = a.here();
}

pub fn bound(a: *Assembler) Error!Label {
    const l = try a.label();
    a.bind(l);
    return l;
}

pub fn offsetOf(a: *const Assembler, l: Label) u32 {
    return a.labels.items[@backingInt(l)];
}

pub fn finish(a: *Assembler) void {
    for (a.fixups.items) |f| {
        const target = a.offsetOf(f.label);
        std.debug.assert(target != unbound);
        const relative = @as(i32, @intCast(target)) - @as(i32, @intCast(f.at + 4));
        std.mem.writeInt(i32, a.code.items[f.at..][0..4], relative, .little);
    }
}

pub fn relocate(a: *Assembler, base: usize) void {
    for (a.externals.items) |e| {
        const relative = @as(i64, @intCast(e.target)) - @as(i64, @intCast(base + e.at + 4));
        std.mem.writeInt(i32, a.code.items[e.at..][0..4], @intCast(relative), .little);
    }
}

fn external(a: *Assembler, target: usize) Error!void {
    try a.externals.append(a.gpa, .{ .at = a.here(), .target = target });
    try a.dword(0);
}

fn reference(a: *Assembler, l: Label) Error!void {
    try a.fixups.append(a.gpa, .{ .at = a.here(), .label = l });
    try a.dword(0);
}

fn low(r: Reg) u8 {
    return @as(u8, @backingInt(r)) & 7;
}

fn high(r: Reg) u8 {
    return @as(u8, @backingInt(r)) >> 3;
}

fn rex(a: *Assembler, size: Size, reg: u8, index: u8, base: u8, force: bool) Error!void {
    const w: u8 = @intFromBool(size == .qword);
    const b = 0x40 | w << 3 | reg << 2 | index << 1 | base;
    if (b != 0x40 or force) try a.byte(b);
}

fn operand(a: *Assembler, reg: u8, m: Mem) Error!void {
    const needs_sib = m.index != null or low(m.base) == 4;
    const rm: u8 = if (needs_sib) 4 else low(m.base);
    const mode: u8 = if (m.disp == 0 and low(m.base) != 5) 0 else if (m.disp >= -128 and m.disp <= 127) 1 else 2;
    try a.byte(mode << 6 | (reg & 7) << 3 | rm);
    if (needs_sib) {
        const index: u8 = if (m.index) |i| low(i) else 4;
        try a.byte(@as(u8, m.scale) << 6 | index << 3 | low(m.base));
    }
    if (mode == 1) try a.byte(@bitCast(@as(i8, @intCast(m.disp)))) else if (mode == 2) try a.dword(m.disp);
}

fn withMemory(a: *Assembler, size: Size, prefix: ?u8, opcode: []const u8, reg: u8, m: Mem, force: bool) Error!void {
    if (prefix) |p| try a.byte(p);
    try a.rex(size, reg >> 3, if (m.index) |i| high(i) else 0, high(m.base), force);
    try a.bytes(opcode);
    try a.operand(reg, m);
}

fn withRegister(a: *Assembler, size: Size, prefix: ?u8, opcode: []const u8, reg: u8, rm: u8) Error!void {
    if (prefix) |p| try a.byte(p);
    try a.rex(size, reg >> 3, 0, rm >> 3, false);
    try a.bytes(opcode);
    try a.byte(0xC0 | (reg & 7) << 3 | (rm & 7));
}

fn n(r: anytype) u8 {
    return @backingInt(r);
}

pub fn load(a: *Assembler, size: Size, d: Reg, m: Mem) Error!void {
    try a.withMemory(size, null, &.{0x8B}, n(d), m, false);
}

pub fn store(a: *Assembler, size: Size, m: Mem, s: Reg) Error!void {
    try a.withMemory(size, null, &.{0x89}, n(s), m, false);
}

pub fn storeByte(a: *Assembler, m: Mem, s: Reg) Error!void {
    try a.withMemory(.dword, null, &.{0x88}, n(s), m, true);
}

pub fn storeWord(a: *Assembler, m: Mem, s: Reg) Error!void {
    try a.withMemory(.dword, 0x66, &.{0x89}, n(s), m, false);
}

pub const Extension = enum(u8) { zero_byte = 0xB6, zero_word = 0xB7, sign_byte = 0xBE, sign_word = 0xBF };

pub fn loadExtended(a: *Assembler, e: Extension, d: Reg, m: Mem) Error!void {
    try a.withMemory(.dword, null, &.{ 0x0F, @backingInt(e) }, n(d), m, false);
}

pub fn storeImmediate(a: *Assembler, size: Size, m: Mem, x: i32) Error!void {
    try a.withMemory(size, null, &.{0xC7}, 0, m, false);
    try a.dword(x);
}

pub fn storeByteImmediate(a: *Assembler, m: Mem, x: u8) Error!void {
    try a.withMemory(.dword, null, &.{0xC6}, 0, m, false);
    try a.byte(x);
}

pub fn compareByte(a: *Assembler, m: Mem, x: u8) Error!void {
    try a.withMemory(.dword, null, &.{0x80}, 7, m, false);
    try a.byte(x);
}

pub fn lea(a: *Assembler, d: Reg, m: Mem) Error!void {
    try a.withMemory(.qword, null, &.{0x8D}, n(d), m, false);
}

pub fn leaLabel(a: *Assembler, d: Reg, l: Label) Error!void {
    try a.rex(.qword, high(d), 0, 0, false);
    try a.byte(0x8D);
    try a.byte(low(d) << 3 | 5);
    try a.reference(l);
}

pub fn move(a: *Assembler, size: Size, d: Reg, s: Reg) Error!void {
    if (d == s and size == .qword) return;
    try a.withRegister(size, null, &.{0x8B}, n(d), n(s));
}

pub fn immediate(a: *Assembler, d: Reg, x: u64) Error!void {
    if (x == 0) return a.alu(.dword, .xor, d, d);
    if (x <= std.math.maxInt(u32)) {
        try a.rex(.dword, 0, 0, high(d), false);
        try a.byte(0xB8 | low(d));
        return a.dword(@bitCast(@as(u32, @intCast(x))));
    }
    try a.rex(.qword, 0, 0, high(d), false);
    try a.byte(0xB8 | low(d));
    try a.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u64, x)));
}

pub fn alu(a: *Assembler, size: Size, op: Alu, d: Reg, s: Reg) Error!void {
    try a.withRegister(size, null, &.{@as(u8, @backingInt(op)) << 3 | 3}, n(d), n(s));
}

pub fn aluMemory(a: *Assembler, size: Size, op: Alu, d: Reg, m: Mem) Error!void {
    try a.withMemory(size, null, &.{@as(u8, @backingInt(op)) << 3 | 3}, n(d), m, false);
}

pub fn aluImmediate(a: *Assembler, size: Size, op: Alu, d: Reg, x: i32) Error!void {
    const short = x >= -128 and x <= 127;
    try a.withRegister(size, null, &.{if (short) 0x83 else 0x81}, @backingInt(op), n(d));
    if (short) try a.byte(@bitCast(@as(i8, @intCast(x)))) else try a.dword(x);
}

pub fn memoryImmediate(a: *Assembler, size: Size, op: Alu, m: Mem, x: i32) Error!void {
    const short = x >= -128 and x <= 127;
    try a.withMemory(size, null, &.{if (short) 0x83 else 0x81}, @backingInt(op), m, false);
    if (short) try a.byte(@bitCast(@as(i8, @intCast(x)))) else try a.dword(x);
}

pub fn testRegister(a: *Assembler, size: Size, x: Reg, y: Reg) Error!void {
    try a.withRegister(size, null, &.{0x85}, n(y), n(x));
}

pub fn shift(a: *Assembler, size: Size, op: Shift, d: Reg, count: u8) Error!void {
    try a.withRegister(size, null, &.{0xC1}, @backingInt(op), n(d));
    try a.byte(count);
}

pub fn shiftByCl(a: *Assembler, size: Size, op: Shift, d: Reg) Error!void {
    try a.withRegister(size, null, &.{0xD3}, @backingInt(op), n(d));
}

pub fn negate(a: *Assembler, d: Reg) Error!void {
    try a.withRegister(.dword, null, &.{0xF7}, 3, n(d));
}

pub fn invert(a: *Assembler, d: Reg) Error!void {
    try a.withRegister(.dword, null, &.{0xF7}, 2, n(d));
}

pub fn multiply(a: *Assembler, size: Size, d: Reg, s: Reg) Error!void {
    try a.withRegister(size, null, &.{ 0x0F, 0xAF }, n(d), n(s));
}

pub fn bitScanForward(a: *Assembler, size: Size, d: Reg, s: Reg) Error!void {
    try a.withRegister(size, null, &.{ 0x0F, 0xBC }, n(d), n(s));
}

pub fn divideUnsigned(a: *Assembler, s: Reg) Error!void {
    try a.withRegister(.dword, null, &.{0xF7}, 6, n(s));
}

pub fn set(a: *Assembler, c: Condition, d: Reg) Error!void {
    try a.rex(.dword, 0, 0, high(d), true);
    try a.bytes(&.{ 0x0F, 0x90 | @as(u8, @backingInt(c)), 0xC0 | low(d) });
}

pub fn zeroExtendByte(a: *Assembler, d: Reg, s: Reg) Error!void {
    try a.rex(.dword, high(d), 0, high(s), true);
    try a.bytes(&.{ 0x0F, 0xB6, 0xC0 | low(d) << 3 | low(s) });
}

pub fn moveIf(a: *Assembler, c: Condition, d: Reg, s: Reg) Error!void {
    try a.withRegister(.qword, null, &.{ 0x0F, 0x40 | @as(u8, @backingInt(c)) }, n(d), n(s));
}

pub fn jump(a: *Assembler, l: Label) Error!void {
    try a.byte(0xE9);
    try a.reference(l);
}

pub fn jumpIf(a: *Assembler, c: Condition, l: Label) Error!void {
    try a.bytes(&.{ 0x0F, 0x80 | @as(u8, @backingInt(c)) });
    try a.reference(l);
}

pub fn jumpOut(a: *Assembler, target: usize) Error!void {
    try a.byte(0xE9);
    try a.external(target);
}

pub fn jumpOutIf(a: *Assembler, c: Condition, target: usize) Error!void {
    try a.bytes(&.{ 0x0F, 0x80 | @as(u8, @backingInt(c)) });
    try a.external(target);
}

pub fn callOut(a: *Assembler, target: usize) Error!void {
    try a.byte(0xE8);
    try a.external(target);
}

pub fn jumpRegister(a: *Assembler, r: Reg) Error!void {
    try a.withRegister(.dword, null, &.{0xFF}, 4, n(r));
}

pub fn callRegister(a: *Assembler, r: Reg) Error!void {
    try a.withRegister(.dword, null, &.{0xFF}, 2, n(r));
}

pub fn ret(a: *Assembler) Error!void {
    try a.byte(0xC3);
}

pub fn trap(a: *Assembler) Error!void {
    try a.byte(0xCC);
}

pub fn push(a: *Assembler, r: Reg) Error!void {
    try a.rex(.dword, 0, 0, high(r), false);
    try a.byte(0x50 | low(r));
}

pub fn pop(a: *Assembler, r: Reg) Error!void {
    try a.rex(.dword, 0, 0, high(r), false);
    try a.byte(0x58 | low(r));
}

pub fn toXmm(a: *Assembler, d: Xmm, s: Reg) Error!void {
    try a.withRegister(.qword, 0x66, &.{ 0x0F, 0x6E }, n(d), n(s));
}

pub fn fromXmm(a: *Assembler, d: Reg, s: Xmm) Error!void {
    try a.withRegister(.qword, 0x66, &.{ 0x0F, 0x7E }, n(s), n(d));
}

pub fn sse(a: *Assembler, op: Sse, d: Xmm, s: Xmm) Error!void {
    try a.withRegister(.dword, 0xF2, &.{ 0x0F, @backingInt(op) }, n(d), n(s));
}

pub fn compareDouble(a: *Assembler, x: Xmm, y: Xmm) Error!void {
    try a.withRegister(.dword, 0x66, &.{ 0x0F, 0x2E }, n(x), n(y));
}

pub fn clear(a: *Assembler, x: Xmm) Error!void {
    try a.withRegister(.dword, null, &.{ 0x0F, 0x57 }, n(x), n(x));
}

pub fn intToDouble(a: *Assembler, size: Size, d: Xmm, s: Reg) Error!void {
    try a.clear(d);
    try a.withRegister(size, 0xF2, &.{ 0x0F, 0x2A }, n(d), n(s));
}

pub fn doubleToInt(a: *Assembler, size: Size, d: Reg, s: Xmm) Error!void {
    try a.withRegister(size, 0xF2, &.{ 0x0F, 0x2C }, n(d), n(s));
}

pub fn floatToDouble(a: *Assembler, d: Xmm, s: Xmm) Error!void {
    try a.withRegister(.dword, 0xF3, &.{ 0x0F, 0x5A }, n(d), n(s));
}

pub fn doubleToFloat(a: *Assembler, d: Xmm, s: Xmm) Error!void {
    try a.withRegister(.dword, 0xF2, &.{ 0x0F, 0x5A }, n(d), n(s));
}

pub const Float = enum(u8) { single = 0xF3, double = 0xF2 };

pub fn loadFloat(a: *Assembler, f: Float, d: Xmm, m: Mem) Error!void {
    try a.withMemory(.dword, @backingInt(f), &.{ 0x0F, 0x10 }, n(d), m, false);
}

pub fn storeFloat(a: *Assembler, f: Float, m: Mem, s: Xmm) Error!void {
    try a.withMemory(.dword, @backingInt(f), &.{ 0x0F, 0x11 }, n(s), m, false);
}

pub fn storeVector(a: *Assembler, m: Mem, s: Xmm) Error!void {
    try a.withMemory(.dword, null, &.{ 0x0F, 0x11 }, n(s), m, false);
}

pub fn duplicate(a: *Assembler, x: Xmm) Error!void {
    try a.withRegister(.dword, 0x66, &.{ 0x0F, 0x6C }, n(x), n(x));
}

test Assembler {
    var a: Assembler = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    try a.load(.qword, .rax, at(.rbx, 0x40));
    try a.load(.dword, .r9, .{ .base = .r13, .index = .r12, .scale = 3 });
    try a.store(.qword, at(.rsp, 0), .r15);
    try a.alu(.dword, .add, .rax, .rcx);
    try a.aluImmediate(.qword, .cmp, .r8, 0x1234);
    try a.shift(.qword, .shr, .rdx, 48);
    try a.toXmm(.xmm1, .r10);
    try a.loadFloat(.double, .xmm0, at(.rbx, 0x100));
    try a.immediate(.r14, 0xFFF9_0000_0000_0000);
    try std.testing.expectEqualSlices(u8, &.{
        0x48, 0x8B, 0x43, 0x40, 0x47, 0x8B, 0x4C, 0xE5, 0x00, 0x4C, 0x89, 0x3C, 0x24, 0x03, 0xC1,
        0x49, 0x81, 0xF8, 0x34, 0x12, 0x00, 0x00, 0x48, 0xC1, 0xEA, 0x30, 0x66, 0x49, 0x0F, 0x6E,
        0xCA, 0xF2, 0x0F, 0x10, 0x83, 0x00, 0x01, 0x00, 0x00, 0x49, 0xBE, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0xF9, 0xFF,
    }, a.code.items);
}
