const std = @import("std");
const Vm = @import("../Vm.zig");
const Frame = Vm.Frame;
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const Object = object.Object;
const bytecode = @import("../bytecode.zig");
const Code = bytecode.Code;
const Closure = bytecode.Closure;
const typed_array = @import("../typed_array.zig");
const Assembler = @import("Assembler.zig");
const at = Assembler.at;
const Memory = @import("Memory.zig");
const support = @import("support.zig");
const jit = @import("../jit.zig");

pub const Shared = struct {
    enter: usize,
    interpret: usize,
    returned: usize,
    failed: usize,
    bail: usize,
    call: usize,
    construct: usize,
    helpers: [helper_count]usize,
    truthy: usize,
    strict_equals: usize,
    typed_get: usize,
    typed_set: usize,
};

pub const HelperName = enum { step, getProperty, setProperty, getIndex, add, remainder, typeOf, newObject, closure, newArray, arrayPush, closeUpvalues };
const helper_count = @typeInfo(HelperName).@"enum".field_names.len;

pub const registers = .rbx;
pub const machine = .r12;
pub const object_bits = .r13;
pub const int_bits = .r14;
pub const empty = .r15;

pub const int_tag = 0xFFF9;
pub const object_tag = 0xFFFA;
pub const string_tag = 0xFFFB;
pub const symbol_tag = 0xFFFC;
pub const special_tag = 0xFFFD;
pub const bigint_tag = 0xFFFE;

pub const vm = struct {
    pub const stack_pointer = @offsetOf(Vm, "stack");
    pub const stack_top = @offsetOf(Vm, "stack_top");
    pub const depth = @offsetOf(Vm, "depth");
    pub const realm = @offsetOf(Vm, "realm");
    pub const interrupt = @offsetOf(Vm, "interrupt");
    pub const allocated = @offsetOf(Vm, "heap") + @offsetOf(@import("../Heap.zig"), "allocated");
    pub const threshold = @offsetOf(Vm, "heap") + @offsetOf(@import("../Heap.zig"), "threshold");
    pub const prototype_epoch = @offsetOf(Vm, "heap") + @offsetOf(@import("../Heap.zig"), "prototype_epoch");
    pub const stack_limit = @offsetOf(Vm, "jit") + @offsetOf(jit.State, "stack_limit");
    pub const result = @offsetOf(Vm, "jit") + @offsetOf(jit.State, "result");
};

pub fn cellOffset() usize {
    var o: Object = undefined;
    o.data = .{ .cell = undefined };
    return @intFromPtr(&o.data.cell) - @intFromPtr(&o);
}

pub fn generate(v: *Vm, m: *Memory) !Shared {
    var g: Generator = .{ .a = .{ .gpa = v.gpa }, .cell = cellOffset() };
    defer g.a.deinit();
    const labels = try g.emit();
    g.a.finish();
    const block = m.install(&g.a) orelse return error.OutOfMemory;
    var s: Shared = undefined;
    inline for (@typeInfo(Shared).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "helpers")) {
            for (&s.helpers, labels.helpers) |*out, l| out.* = block.base + g.a.offsetOf(l);
        } else @field(s, name) = block.base + g.a.offsetOf(@field(labels, name));
    }
    return s;
}

const Labels = struct {
    enter: Assembler.Label,
    interpret: Assembler.Label,
    returned: Assembler.Label,
    failed: Assembler.Label,
    bail: Assembler.Label,
    call: Assembler.Label,
    construct: Assembler.Label,
    helpers: [helper_count]Assembler.Label,
    truthy: Assembler.Label,
    strict_equals: Assembler.Label,
    typed_get: Assembler.Label,
    typed_set: Assembler.Label,
};

pub fn finishEntry(a: *Assembler) Assembler.Error!void {
    try a.immediate(object_bits, @as(u64, object_tag) << 48);
    try restoreConstants(a);
}

fn restoreConstants(a: *Assembler) Assembler.Error!void {
    try a.immediate(int_bits, @as(u64, int_tag) << 48);
    try a.immediate(empty, @backingInt(Value.empty));
}

const traces_allocations = @import("builtin").mode == .debug;

fn gate() callconv(.naked) void {
    asm volatile (
        \\.cfi_undefined %%rip
        \\subq $8, %%rsp
        \\callq *%%rax
        \\addq $8, %%rsp
        \\retq
    );
}

fn callZig(a: *Assembler, address: usize) Assembler.Error!void {
    try a.immediate(.rax, address);
    if (!traces_allocations) return a.callRegister(.rax);
    try a.immediate(.r11, @intFromPtr(&gate));
    try a.callRegister(.r11);
}

const Generator = struct {
    a: Assembler,
    cell: usize,

    const saved = [_]Assembler.Reg{ .rbx, .r12, .r13, .r14, .r15 };

    fn emit(g: *Generator) !Labels {
        const a = &g.a;
        var l: Labels = undefined;
        l.interpret = try a.bound();
        try g.leave(.interpret);
        l.failed = try a.bound();
        try g.leave(.failed);
        l.returned = try a.bound();
        try a.store(.qword, at(machine, vm.result), .rax);
        try g.leave(.returned);
        l.bail = try a.bound();
        try a.load(.qword, .rax, at(.rsp, 0));
        try a.store(.dword, at(.rax, @offsetOf(Frame, "pc")), .rdx);
        try a.jump(l.interpret);
        l.enter = try a.bound();
        try g.enter();
        inline for (@typeInfo(HelperName).@"enum".field_names, 0..) |name, i| {
            l.helpers[i] = try a.bound();
            try g.helper(@intFromPtr(&@field(support, name)), l.failed);
        }
        l.call = try a.bound();
        try g.call(l);
        l.construct = try a.bound();
        try g.begin(@intFromPtr(&support.construct), l);
        l.truthy = try a.bound();
        try g.pure(@intFromPtr(&support.truthy));
        l.strict_equals = try a.bound();
        try g.pure(@intFromPtr(&support.strictEquals));
        l.typed_get = try a.bound();
        try g.typedGet();
        l.typed_set = try a.bound();
        try g.typedSet();
        return l;
    }

    fn enter(g: *Generator) !void {
        const a = &g.a;
        try a.push(.rbp);
        try a.move(.qword, .rbp, .rsp);
        for (saved) |r| try a.push(r);
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.store(.qword, at(.rsp, 0), .rsi);
        try a.move(.qword, machine, .rdi);
        try a.load(.qword, registers, at(.rsi, @offsetOf(Frame, "registers")));
        try finishEntry(a);
        try a.load(.qword, .rax, at(machine, vm.result));
        try a.jumpRegister(.rdx);
    }

    fn leave(g: *Generator, outcome: jit.Outcome) !void {
        const a = &g.a;
        try a.immediate(.rax, @backingInt(outcome));
        try a.aluImmediate(.qword, .add, .rsp, 8);
        var i: usize = saved.len;
        while (i > 0) {
            i -= 1;
            try a.pop(saved[i]);
        }
        try a.pop(.rbp);
        try a.ret();
    }

    fn helper(g: *Generator, address: usize, failed: Assembler.Label) !void {
        const a = &g.a;
        const bad = try a.label();
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .rdi, machine);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.lea(.rcx, at(.rdx, 1));
        try a.store(.dword, at(.rsi, @offsetOf(Frame, "pc")), .rcx);
        try callZig(a, address);
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, bad);
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();
        a.bind(bad);
        try a.aluImmediate(.qword, .add, .rsp, 16);
        try a.jump(failed);
    }

    fn pure(g: *Generator, address: usize) !void {
        const a = &g.a;
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .rdi, .rax);
        try a.move(.qword, .rsi, .rcx);
        try callZig(a, address);
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();
    }

    fn begin(g: *Generator, address: usize, l: Labels) !void {
        const a = &g.a;
        const done = try a.label();
        try a.move(.qword, .rdi, machine);
        try a.load(.qword, .rsi, at(.rsp, 0));
        try a.lea(.rax, at(.rdx, 1));
        try a.store(.dword, at(.rsi, @offsetOf(Frame, "pc")), .rax);
        try callZig(a, address);
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, l.failed);
        try a.testRegister(.qword, .rax, .rax);
        try a.jumpIf(.equal, done);
        try a.aluImmediate(.qword, .cmp, .rax, 1);
        try a.jumpIf(.equal, l.interpret);
        try a.load(.qword, .rcx, at(.rsp, 0));
        try a.aluImmediate(.qword, .add, .rcx, @sizeOf(Frame));
        try a.store(.qword, at(.rsp, 0), .rcx);
        try a.load(.qword, registers, at(.rcx, @offsetOf(Frame, "registers")));
        try a.jumpRegister(.rax);
        a.bind(done);
        try a.load(.qword, .rax, at(machine, vm.result));
        try a.load(.qword, .rcx, at(.rsp, 0));
        try a.load(.qword, .rcx, at(.rcx, @offsetOf(Frame, "return_address")));
        try a.jumpRegister(.rcx);
    }

    fn call(g: *Generator, l: Labels) !void {
        const a = &g.a;
        const slow = try a.label();
        try a.load(.qword, .rax, .{ .base = registers, .index = .rsi });
        try a.alu(.qword, .xor, .rax, object_bits);
        try a.move(.qword, .r9, .rax);
        try a.shift(.qword, .shr, .r9, 48);
        try a.jumpIf(.not_equal, slow);
        try a.compareByte(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.function));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, at(.rax, g.cell));
        try a.load(.qword, .r10, at(.r9, @offsetOf(Closure, "code")));
        try a.load(.qword, .r11, at(.r10, @offsetOf(Code, "native")));
        try a.testRegister(.qword, .r11, .r11);
        try a.jumpIf(.equal, slow);
        try a.memoryImmediate(.qword, .cmp, at(.r11, @offsetOf(jit.Native, "call_entry")), 0);
        try a.jumpIf(.equal, slow);
        try a.load(.qword, .r11, at(machine, vm.allocated));
        try a.aluMemory(.qword, .cmp, .r11, at(machine, vm.threshold));
        try a.jumpIf(.above_equal, slow);
        try a.load(.dword, .r11, at(.r10, @offsetOf(Code, "register_count")));
        try a.aluMemory(.qword, .add, .r11, at(machine, vm.stack_top));
        try a.aluMemory(.qword, .cmp, .r11, at(machine, vm.stack_limit));
        try a.jumpIf(.above, slow);
        try a.memoryImmediate(.dword, .cmp, at(machine, vm.depth), Vm.max_depth);
        try a.jumpIf(.above_equal, slow);

        try a.load(.qword, .r14, at(.rsp, 0));
        try a.aluImmediate(.dword, .add, .rdx, 1);
        try a.store(.dword, at(.r14, @offsetOf(Frame, "pc")), .rdx);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "return_address")), .rcx);
        try a.aluImmediate(.qword, .add, .r14, @sizeOf(Frame));
        try a.store(.qword, at(.rsp, 0), .r14);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "code")), .r10);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "closure")), .r9);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "callee")), .rax);
        try a.load(.qword, .rax, .{ .base = registers, .index = .rsi, .disp = 8 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "this")), .rax);
        try a.lea(.rsi, .{ .base = registers, .index = .rsi, .disp = 16 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments")), .rsi);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments") + 8), .rdi);
        try a.storeWord(at(.r14, @offsetOf(Frame, "destination")), .r8);
        try a.storeImmediate(.dword, at(.r14, @offsetOf(Frame, "pc")), 0);
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "is_entry")), 0);
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "is_construct")), 0);
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "resume_mode")), 0);
        try a.storeImmediate(.qword, at(.r14, @offsetOf(Frame, "generator")), 0);
        try a.storeImmediate(.qword, at(.r14, @offsetOf(Frame, "upvalues")), 0);
        try a.lea(.rax, .{ .base = empty, .disp = -4 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "new_target")), .rax);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "resume_value")), .rax);
        try a.load(.qword, .rcx, at(machine, vm.stack_top));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_top")), .rcx);
        try a.store(.qword, at(machine, vm.stack_top), .r11);
        try a.load(.qword, .rdx, at(machine, vm.stack_pointer));
        try a.lea(registers, .{ .base = .rdx, .index = .rcx, .scale = 3 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "registers")), registers);
        try a.load(.qword, .rcx, at(machine, vm.realm));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_realm")), .rcx);
        try a.load(.qword, .rcx, at(.r9, @offsetOf(Closure, "realm")));
        try a.store(.qword, at(machine, vm.realm), .rcx);
        try a.load(.qword, .rcx, at(.r9, @offsetOf(Closure, "external")));
        try a.lea(.rdx, at(.r9, @sizeOf(Closure)));
        try a.testRegister(.qword, .rcx, .rcx);
        try a.moveIf(.equal, .rcx, .rdx);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "upvalue_table")), .rcx);
        try a.memoryImmediate(.dword, .add, at(machine, vm.depth), 1);
        try a.load(.qword, .r11, at(.r10, @offsetOf(Code, "native")));
        try a.load(.qword, .r11, at(.r11, @offsetOf(jit.Native, "call_entry")));
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        try a.jumpRegister(.r11);

        a.bind(slow);
        try g.begin(@intFromPtr(&support.call), l);
    }

    const View = typed_array.View;
    const Buffer = typed_array.Buffer;

    fn elementAddress(g: *Generator, fail: Assembler.Label) !void {
        const a = &g.a;
        try a.load(.qword, .rsi, at(.rax, g.cell));
        try a.aluMemory(.qword, .cmp, .rcx, at(.rsi, @offsetOf(View, "count")));
        try a.jumpIf(.above_equal, fail);
        try a.load(.qword, .rdi, at(.rsi, @offsetOf(View, "buffer")));
        try a.load(.qword, .rdi, at(.rdi, g.cell));
        try a.load(.qword, .r8, at(.rsi, @offsetOf(View, "end")));
        try a.aluMemory(.qword, .cmp, .r8, at(.rdi, @offsetOf(Buffer, "length")));
        try a.jumpIf(.above, fail);
        try a.load(.qword, .r8, at(.rdi, @offsetOf(Buffer, "memory")));
        try a.aluMemory(.qword, .add, .r8, at(.rsi, @offsetOf(View, "offset")));
        try a.loadExtended(.zero_byte, .rsi, at(.rsi, @offsetOf(View, "kind")));
    }

    const order = [_]typed_array.Kind{ .uint8, .float64, .int32, .uint8_clamped, .float32, .uint32, .uint16, .int16, .int8 };

    fn element(kind: typed_array.Kind) Assembler.Mem {
        return .{ .base = .r8, .index = .rcx, .scale = switch (kind.size()) {
            1 => 0,
            2 => 1,
            4 => 2,
            else => 3,
        } };
    }

    fn typedGet(g: *Generator) !void {
        const a = &g.a;
        const fail = try a.label();
        const integer = try a.label();
        const double = try a.label();
        try g.elementAddress(fail);
        for (order) |kind| {
            const next = try a.label();
            try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(kind));
            try a.jumpIf(.not_equal, next);
            const m = element(kind);
            switch (kind) {
                .uint8, .uint8_clamped => try a.loadExtended(.zero_byte, .rax, m),
                .int8 => try a.loadExtended(.sign_byte, .rax, m),
                .uint16 => try a.loadExtended(.zero_word, .rax, m),
                .int16 => try a.loadExtended(.sign_word, .rax, m),
                .int32 => try a.load(.dword, .rax, m),
                .uint32 => {
                    try a.load(.dword, .rax, m);
                    try a.testRegister(.dword, .rax, .rax);
                    try a.jumpIf(.no_sign, integer);
                    try a.intToDouble(.qword, .xmm0, .rax);
                },
                .float32 => {
                    try a.loadFloat(.single, .xmm0, m);
                    try a.floatToDouble(.xmm0, .xmm0);
                },
                .float64 => try a.loadFloat(.double, .xmm0, m),
                else => unreachable,
            }
            try a.jump(switch (kind) {
                .uint32, .float32, .float64 => double,
                else => integer,
            });
            a.bind(next);
        }
        a.bind(fail);
        try a.immediate(.rdi, 0);
        try a.ret();
        a.bind(double);
        try boxNumber(a);
        try a.immediate(.rdi, 1);
        try a.ret();
        a.bind(integer);
        try a.alu(.qword, .or_, .rax, int_bits);
        try a.immediate(.rdi, 1);
        try a.ret();
    }

    fn typedSet(g: *Generator) !void {
        const a = &g.a;
        const fail = try a.label();
        const done = try a.label();
        const is_int = try a.label();
        const truncated = try a.label();
        const have_double = try a.label();
        const have_int = try a.label();
        try g.elementAddress(fail);
        try a.move(.qword, .rdi, .rdx);
        try a.shift(.qword, .shr, .rdi, 48);
        try a.aluImmediate(.dword, .cmp, .rdi, int_tag);
        try a.jumpIf(.above, fail);
        try a.jumpIf(.equal, is_int);
        try a.toXmm(.xmm0, .rdx);
        try a.jump(have_double);
        a.bind(is_int);
        try a.intToDouble(.dword, .xmm0, .rdx);
        a.bind(have_double);
        try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(typed_array.Kind.float32));
        {
            const next = try a.label();
            try a.jumpIf(.not_equal, next);
            try a.doubleToFloat(.xmm0, .xmm0);
            try a.storeFloat(.single, element(.float32), .xmm0);
            try a.jump(done);
            a.bind(next);
        }
        try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(typed_array.Kind.float64));
        {
            const next = try a.label();
            try a.jumpIf(.not_equal, next);
            try a.storeFloat(.double, element(.float64), .xmm0);
            try a.jump(done);
            a.bind(next);
        }
        try a.aluImmediate(.dword, .cmp, .rdi, int_tag);
        try a.jumpIf(.equal, have_int);
        try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(typed_array.Kind.uint8_clamped));
        try a.jumpIf(.equal, fail);
        a.bind(truncated);
        try truncate(a, .rdx, .xmm0, fail);
        a.bind(have_int);
        for (order) |kind| {
            if (kind == .float32 or kind == .float64) continue;
            const next = try a.label();
            try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(kind));
            try a.jumpIf(.not_equal, next);
            if (kind == .uint8_clamped) {
                try a.testRegister(.dword, .rdx, .rdx);
                const positive = try a.label();
                try a.jumpIf(.no_sign, positive);
                try a.immediate(.rdx, 0);
                a.bind(positive);
                try a.immediate(.rdi, 255);
                try a.alu(.dword, .cmp, .rdx, .rdi);
                const small = try a.label();
                try a.jumpIf(.below_equal, small);
                try a.move(.dword, .rdx, .rdi);
                a.bind(small);
            }
            const m = element(kind);
            switch (kind.size()) {
                1 => try a.storeByte(m, .rdx),
                2 => try a.storeWord(m, .rdx),
                else => try a.store(.dword, m, .rdx),
            }
            try a.jump(done);
            a.bind(next);
        }
        a.bind(fail);
        try a.immediate(.rdi, 0);
        try a.ret();
        a.bind(done);
        try a.immediate(.rdi, 1);
        try a.ret();
    }
};

pub fn truncate(a: *Assembler, d: Assembler.Reg, x: Assembler.Xmm, fail: Assembler.Label) !void {
    try a.doubleToInt(.qword, d, x);
    try a.immediate(.rdi, 1 << 63);
    try a.alu(.qword, .cmp, .rdi, d);
    try a.jumpIf(.equal, fail);
    try a.move(.dword, d, d);
}

pub fn boxNumber(a: *Assembler) !void {
    const double = try a.label();
    const integer = try a.label();
    const invalid = try a.label();
    const done = try a.label();
    try a.doubleToInt(.dword, .rax, .xmm0);
    try a.intToDouble(.dword, .xmm1, .rax);
    try a.compareDouble(.xmm0, .xmm1);
    try a.jumpIf(.not_equal, double);
    try a.jumpIf(.parity, invalid);
    try a.testRegister(.dword, .rax, .rax);
    try a.jumpIf(.not_equal, integer);
    try a.fromXmm(.rax, .xmm0);
    try a.testRegister(.qword, .rax, .rax);
    try a.jumpIf(.not_equal, done);
    a.bind(integer);
    try a.alu(.qword, .or_, .rax, int_bits);
    try a.jump(done);
    a.bind(invalid);
    try a.immediate(.rax, @backingInt(Value.nan));
    try a.jump(done);
    a.bind(double);
    try a.fromXmm(.rax, .xmm0);
    a.bind(done);
}
