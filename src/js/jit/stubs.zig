const std = @import("std");
const Vm = @import("../Vm.zig");
const Frame = Vm.Frame;
const Heap = @import("../Heap.zig");
const Realm = @import("../Realm.zig");
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const Object = object.Object;
const String = @import("../string.zig").String;
const bytecode = @import("../bytecode.zig");
const Code = bytecode.Code;
const Closure = bytecode.Closure;
const typed_array = @import("../typed_array.zig");
const generator = @import("../generator.zig");
const Assembler = @import("Assembler.zig");
const at = Assembler.at;
const Memory = @import("Memory.zig");
const support = @import("support.zig");
const jit = @import("../jit.zig");
const Site = jit.Site;
const ConstructSite = jit.ConstructSite;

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
    find_property: usize,
    find_string_property: usize,
    find_store: usize,
    find_store_index: usize,
    find_index: usize,
    new_object: usize,
    new_array: usize,
    closure: usize,
    for_in_next: usize,
    type_of: usize,
};

pub const HelperName = enum { step, getProperty, setProperty, getIndex, add, remainder, typeOf, newObject, closure, newArray, arrayPush, closeUpvalues, setIndex, defineField, forInStart, forInNext, looseEquals, inOp, instanceOf, copyProperties, createRest, createArguments, arraySpread };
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
    pub const target = @offsetOf(Vm, "jit") + @offsetOf(jit.State, "target");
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
    find_property: Assembler.Label,
    find_string_property: Assembler.Label,
    find_store: Assembler.Label,
    find_store_index: Assembler.Label,
    find_index: Assembler.Label,
    new_object: Assembler.Label,
    new_array: Assembler.Label,
    closure: Assembler.Label,
    for_in_next: Assembler.Label,
    type_of: Assembler.Label,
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
            try g.helper(@intFromPtr(&@field(support, name)), l.failed, comptime std.mem.eql(u8, name, "getProperty"));
        }
        l.call = try a.bound();
        try g.call(l);
        l.construct = try a.bound();
        try g.construct(l);
        l.truthy = try a.bound();
        try g.pure(@intFromPtr(&support.truthy));
        l.strict_equals = try a.bound();
        try g.atomsDiffer();
        try g.pure(@intFromPtr(&support.strictEquals));
        l.typed_get = try a.bound();
        try g.typedGet();
        l.typed_set = try a.bound();
        try g.typedSet();
        const probe = try a.label();
        l.find_index = try a.bound();
        try g.findIndex(probe, l.helpers[@backingInt(HelperName.getIndex)]);
        l.find_property = try a.bound();
        try a.load(.qword, .rdi, at(.rcx, @offsetOf(bytecode.Cache, "key")));
        try a.leaLabel(.r10, l.helpers[@backingInt(HelperName.getProperty)]);
        try g.findProperty(true, l.failed);
        l.find_string_property = try a.bound();
        try g.findStringProperty(l.helpers[@backingInt(HelperName.getProperty)]);
        a.bind(probe);
        try g.findProperty(false, l.failed);
        l.find_store = try a.bound();
        try g.findStore(l.helpers[@backingInt(HelperName.setProperty)], l.failed);
        l.find_store_index = try a.bound();
        try g.findStoreIndex(l.helpers[@backingInt(HelperName.setIndex)], l.failed);
        l.new_object = try a.bound();
        try g.newObject(l.helpers[@backingInt(HelperName.newObject)], .object_prototype, .object);
        l.new_array = try a.bound();
        try g.newObject(l.helpers[@backingInt(HelperName.newArray)], .array_prototype, .array);
        l.closure = try a.bound();
        try g.closure(l.helpers[@backingInt(HelperName.closure)]);
        l.for_in_next = try a.bound();
        try g.forInNext(l.helpers[@backingInt(HelperName.forInNext)]);
        l.type_of = try a.bound();
        try g.typeOf(l.helpers[@backingInt(HelperName.typeOf)]);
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

    /// A helper that can enter a function has it return to where the helper itself would have.
    fn helper(g: *Generator, address: usize, failed: Assembler.Label, can_enter: bool) !void {
        const a = &g.a;
        const bad = try a.label();
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .rdi, machine);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.lea(.rcx, at(.rdx, 1));
        try a.store(.dword, at(.rsi, @offsetOf(Frame, "pc")), .rcx);
        if (can_enter) try a.load(.qword, .rcx, at(.rsp, 8));
        try callZig(a, address);
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, bad);
        const entered = try a.label();
        if (can_enter) {
            comptime std.debug.assert(support.entered_getter == @as(u64, @bitCast(@as(i64, -2))));
            try a.aluImmediate(.qword, .cmp, .rax, -2);
            try a.jumpIf(.equal, entered);
        }
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();
        if (can_enter) {
            a.bind(entered);
            try a.aluImmediate(.qword, .add, .rsp, 16);
            try a.load(.qword, .rcx, at(.rsp, 0));
            try a.aluImmediate(.qword, .add, .rcx, @sizeOf(Frame));
            try a.store(.qword, at(.rsp, 0), .rcx);
            try a.load(.qword, registers, at(.rcx, @offsetOf(Frame, "registers")));
            try a.load(.qword, .rax, at(machine, vm.target));
            try a.jumpRegister(.rax);
        }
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

    fn atomsDiffer(g: *Generator) !void {
        const a = &g.a;
        const unsure = try a.label();
        const differ = try a.label();
        for ([_]Assembler.Reg{ .rax, .rcx }, [_]Assembler.Reg{ .rsi, .rdi }) |value, pointer| {
            try a.move(.qword, pointer, value);
            try a.shift(.qword, .shr, pointer, 48);
            try a.aluImmediate(.dword, .cmp, pointer, string_tag);
            try a.jumpIf(.not_equal, unsure);
            try a.move(.qword, pointer, value);
            try a.shift(.qword, .shl, pointer, 16);
            try a.shift(.qword, .shr, pointer, 16);
        }
        try a.load(.dword, .rdx, at(.rsi, @offsetOf(String, "len")));
        try a.aluMemory(.dword, .cmp, .rdx, at(.rdi, @offsetOf(String, "len")));
        try a.jumpIf(.not_equal, differ);
        try a.compareByte(at(.rsi, @offsetOf(String, "atom")), 0);
        try a.jumpIf(.equal, unsure);
        try a.compareByte(at(.rdi, @offsetOf(String, "atom")), 0);
        try a.jumpIf(.equal, unsure);
        a.bind(differ);
        try a.alu(.dword, .xor, .rax, .rax);
        try a.ret();
        a.bind(unsure);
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
        const known = try a.label();
        const unknown = try a.label();
        const do_native = try a.label();
        try a.load(.qword, .rax, .{ .base = registers, .index = .rsi });
        try a.alu(.qword, .xor, .rax, object_bits);
        try a.aluMemory(.qword, .cmp, .rax, at(.r10, @offsetOf(Site, "callee")));
        try a.jumpIf(.equal, known);
        try a.aluMemory(.qword, .cmp, .rax, at(.r10, @offsetOf(Site, "native_callee")));
        try a.jumpIf(.equal, do_native);
        try a.jump(unknown);
        a.bind(known);
        try a.load(.qword, .r11, at(machine, vm.allocated));
        try a.aluMemory(.qword, .cmp, .r11, at(machine, vm.threshold));
        try a.jumpIf(.above_equal, slow);
        try a.load(.dword, .r11, at(.r10, @offsetOf(Site, "register_count")));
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
        try a.store(.qword, at(.r14, @offsetOf(Frame, "callee")), .rax);
        try a.load(.qword, .rax, at(.r10, @offsetOf(Site, "code")));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "code")), .rax);
        try a.load(.qword, .rax, at(.r10, @offsetOf(Site, "closure")));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "closure")), .rax);
        try a.load(.qword, .rax, .{ .base = registers, .index = .rsi, .disp = 8 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "this")), .rax);
        try a.lea(.rsi, .{ .base = registers, .index = .rsi, .disp = 16 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments")), .rsi);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments") + 8), .rdi);
        try a.storeWord(at(.r14, @offsetOf(Frame, "destination")), .r8);
        try g.initFrameDefaults();
        try a.load(.qword, .rcx, at(machine, vm.stack_top));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_top")), .rcx);
        try a.store(.qword, at(machine, vm.stack_top), .r11);
        try a.load(.qword, .rdx, at(machine, vm.stack_pointer));
        try a.lea(registers, .{ .base = .rdx, .index = .rcx, .scale = 3 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "registers")), registers);
        try a.load(.qword, .rcx, at(machine, vm.realm));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_realm")), .rcx);
        try a.load(.qword, .rcx, at(.r10, @offsetOf(Site, "realm")));
        try a.store(.qword, at(machine, vm.realm), .rcx);
        try a.load(.qword, .rcx, at(.r10, @offsetOf(Site, "upvalue_table")));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "upvalue_table")), .rcx);
        try a.memoryImmediate(.dword, .add, at(machine, vm.depth), 1);
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        try a.load(.qword, .r11, at(.r10, @offsetOf(Site, "entry")));
        try a.jumpRegister(.r11);

        const check_native = try a.label();
        a.bind(unknown);
        try a.move(.qword, .r9, .rax);
        try a.shift(.qword, .shr, .r9, 48);
        try a.jumpIf(.not_equal, slow);
        try a.compareByte(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.function));
        try a.jumpIf(.not_equal, check_native);
        try a.load(.qword, .r9, at(.rax, g.cell));
        try a.load(.qword, .r11, at(.r9, @offsetOf(Closure, "code")));
        try a.memoryImmediate(.qword, .cmp, at(.r11, @offsetOf(Code, "call_entry")), 0);
        try a.jumpIf(.equal, slow);
        try a.store(.qword, at(.r10, @offsetOf(Site, "callee")), .rax);
        try a.store(.qword, at(.r10, @offsetOf(Site, "closure")), .r9);
        try a.store(.qword, at(.r10, @offsetOf(Site, "code")), .r11);
        try a.load(.qword, .r14, at(.r11, @offsetOf(Code, "call_entry")));
        try a.store(.qword, at(.r10, @offsetOf(Site, "entry")), .r14);
        try a.load(.dword, .r14, at(.r11, @offsetOf(Code, "register_count")));
        try a.store(.qword, at(.r10, @offsetOf(Site, "register_count")), .r14);
        try a.load(.qword, .r14, at(.r9, @offsetOf(Closure, "realm")));
        try a.store(.qword, at(.r10, @offsetOf(Site, "realm")), .r14);
        try a.load(.qword, .r14, at(.r9, @offsetOf(Closure, "external")));
        try a.lea(.r11, at(.r9, @sizeOf(Closure)));
        try a.testRegister(.qword, .r14, .r14);
        try a.moveIf(.equal, .r14, .r11);
        try a.store(.qword, at(.r10, @offsetOf(Site, "upvalue_table")), .r14);
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        try a.jump(known);

        const Native = @import("../function.zig").Native;
        const try_call_fn = try a.label();
        const try_apply_fn = try a.label();
        const call_fn_js = try a.label();
        a.bind(check_native);
        try a.compareByte(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.native_function));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, at(.rax, g.cell));
        try a.loadExtended(.zero_byte, .r9, at(.r9, @offsetOf(Native, "dispatch")));
        try a.aluImmediate(.dword, .cmp, .r9, @backingInt(Native.Dispatch.direct));
        try a.jumpIf(.not_equal, try_call_fn);
        try a.store(.qword, at(.r10, @offsetOf(Site, "native_callee")), .rax);
        a.bind(do_native);
        try a.push(.rcx);
        try a.push(.r8);
        try a.move(.qword, .r9, .rdi);
        try a.lea(.r8, .{ .base = registers, .index = .rsi, .disp = 8 });
        try a.move(.qword, .rcx, .rax);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.move(.qword, .rdi, machine);
        try callZig(a, @intFromPtr(&support.callNative));
        try a.pop(.r8);
        try a.pop(.rcx);
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, l.failed);
        try a.store(.qword, .{ .base = registers, .index = .r8, .scale = 3 }, .rax);
        try a.jumpRegister(.rcx);

        a.bind(try_call_fn);
        try a.aluImmediate(.dword, .cmp, .r9, @backingInt(Native.Dispatch.call_fn));
        try a.jumpIf(.not_equal, try_apply_fn);
        try a.testRegister(.qword, .rdi, .rdi);
        try a.jumpIf(.equal, slow);
        try a.load(.qword, .r11, .{ .base = registers, .index = .rsi, .disp = 8 });
        try a.alu(.qword, .xor, .r11, object_bits);
        try a.move(.qword, .r9, .r11);
        try a.shift(.qword, .shr, .r9, 48);
        try a.jumpIf(.not_equal, slow);
        try a.compareByte(at(.r11, @offsetOf(Object, "class")), @backingInt(object.Class.native_function));
        try a.jumpIf(.not_equal, call_fn_js);
        try a.load(.qword, .r9, at(.r11, g.cell));
        try a.compareByte(at(.r9, @offsetOf(Native, "dispatch")), @backingInt(Native.Dispatch.direct));
        try a.jumpIf(.not_equal, slow);
        try a.move(.qword, .rax, .r11);
        try a.aluImmediate(.qword, .add, .rsi, 8);
        try a.aluImmediate(.qword, .sub, .rdi, 1);
        try a.jump(do_native);

        a.bind(call_fn_js);
        try a.compareByte(at(.r11, @offsetOf(Object, "class")), @backingInt(object.Class.function));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, at(.r11, g.cell));
        try a.load(.qword, .rax, at(.r9, @offsetOf(Closure, "code")));
        try a.memoryImmediate(.qword, .cmp, at(.rax, @offsetOf(Code, "call_entry")), 0);
        try a.jumpIf(.equal, slow);
        try a.load(.qword, .r10, at(machine, vm.allocated));
        try a.aluMemory(.qword, .cmp, .r10, at(machine, vm.threshold));
        try a.jumpIf(.above_equal, slow);
        try a.load(.dword, .r10, at(.rax, @offsetOf(Code, "register_count")));
        try a.aluMemory(.qword, .add, .r10, at(machine, vm.stack_top));
        try a.aluMemory(.qword, .cmp, .r10, at(machine, vm.stack_limit));
        try a.jumpIf(.above, slow);
        try a.memoryImmediate(.dword, .cmp, at(machine, vm.depth), Vm.max_depth);
        try a.jumpIf(.above_equal, slow);

        try a.load(.qword, .r14, at(.rsp, 0));
        try a.aluImmediate(.dword, .add, .rdx, 1);
        try a.store(.dword, at(.r14, @offsetOf(Frame, "pc")), .rdx);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "return_address")), .rcx);
        try a.aluImmediate(.qword, .add, .r14, @sizeOf(Frame));
        try a.store(.qword, at(.rsp, 0), .r14);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "callee")), .r11);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "code")), .rax);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "closure")), .r9);
        try a.load(.qword, .r11, .{ .base = registers, .index = .rsi, .disp = 16 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "this")), .r11);
        try a.lea(.rsi, .{ .base = registers, .index = .rsi, .disp = 24 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments")), .rsi);
        try a.aluImmediate(.qword, .sub, .rdi, 1);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments") + 8), .rdi);
        try a.storeWord(at(.r14, @offsetOf(Frame, "destination")), .r8);
        try g.initFrameDefaults();
        try a.load(.qword, .rcx, at(machine, vm.stack_top));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_top")), .rcx);
        try a.store(.qword, at(machine, vm.stack_top), .r10);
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
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        try a.load(.qword, .r11, at(.rax, @offsetOf(Code, "call_entry")));
        try a.jumpRegister(.r11);

        const apply_no_args = try a.label();
        const apply_have_args = try a.label();
        const apply_js = try a.label();
        const apply_slow = try a.label();
        a.bind(try_apply_fn);
        try a.aluImmediate(.dword, .cmp, .r9, @backingInt(Native.Dispatch.apply_fn));
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.qword, .cmp, .rdi, 1);
        try a.jumpIf(.equal, apply_no_args);
        try a.aluImmediate(.qword, .cmp, .rdi, 2);
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, .{ .base = registers, .index = .rsi, .disp = 24 });
        try a.lea(.r10, .{ .base = empty, .disp = -4 });
        try a.alu(.qword, .cmp, .r9, .r10);
        try a.jumpIf(.equal, apply_no_args);
        try a.lea(.r10, .{ .base = empty, .disp = -3 });
        try a.alu(.qword, .cmp, .r9, .r10);
        try a.jumpIf(.equal, apply_no_args);
        try a.alu(.qword, .xor, .r9, object_bits);
        try a.move(.qword, .r10, .r9);
        try a.shift(.qword, .shr, .r10, 48);
        try a.jumpIf(.not_equal, slow);
        try a.compareByte(at(.r9, @offsetOf(Object, "class")), @backingInt(object.Class.array));
        try a.jumpIf(.not_equal, slow);
        try a.load(.dword, .r10, at(.r9, @offsetOf(Object, "element_count")));
        try a.aluMemory(.dword, .cmp, .r10, at(.r9, @offsetOf(Object, "length")));
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.dword, .cmp, .r10, 16);
        try a.jumpIf(.above, slow);
        try a.load(.qword, .rax, at(.r9, @offsetOf(Object, "elements")));
        try a.testRegister(.dword, .r10, .r10);
        try a.jumpIf(.equal, apply_have_args);
        try a.move(.qword, .r11, .r10);
        const hole_loop = try a.bound();
        try a.aluImmediate(.qword, .sub, .r11, 1);
        try a.aluMemory(.qword, .cmp, empty, .{ .base = .rax, .index = .r11, .scale = 3 });
        try a.jumpIf(.equal, slow);
        try a.testRegister(.qword, .r11, .r11);
        try a.jumpIf(.not_equal, hole_loop);
        try a.jump(apply_have_args);

        a.bind(apply_no_args);
        try a.immediate(.r10, 0);
        try a.immediate(.rax, 0);

        a.bind(apply_have_args);
        try a.load(.qword, .r11, .{ .base = registers, .index = .rsi, .disp = 8 });
        try a.alu(.qword, .xor, .r11, object_bits);
        try a.move(.qword, .r9, .r11);
        try a.shift(.qword, .shr, .r9, 48);
        try a.jumpIf(.not_equal, slow);
        try a.compareByte(at(.r11, @offsetOf(Object, "class")), @backingInt(object.Class.native_function));
        try a.jumpIf(.not_equal, apply_js);
        try a.load(.qword, .r9, at(.r11, g.cell));
        try a.compareByte(at(.r9, @offsetOf(Native, "dispatch")), @backingInt(Native.Dispatch.direct));
        try a.jumpIf(.not_equal, slow);
        try a.push(.rcx);
        try a.push(.r8);
        try a.move(.qword, .r9, .r10);
        try a.move(.qword, .r8, .rax);
        try a.move(.qword, .rcx, .r11);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.move(.qword, .rdi, machine);
        try callZig(a, @intFromPtr(&support.callNativeApply));
        try a.pop(.r8);
        try a.pop(.rcx);
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, l.failed);
        try a.store(.qword, .{ .base = registers, .index = .r8, .scale = 3 }, .rax);
        try a.jumpRegister(.rcx);

        a.bind(apply_js);
        try a.compareByte(at(.r11, @offsetOf(Object, "class")), @backingInt(object.Class.function));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, at(.r11, g.cell));
        try a.load(.qword, .rdi, at(.r9, @offsetOf(Closure, "code")));
        try a.memoryImmediate(.qword, .cmp, at(.rdi, @offsetOf(Code, "call_entry")), 0);
        try a.jumpIf(.equal, slow);
        try a.load(.qword, .r14, at(machine, vm.allocated));
        try a.aluMemory(.qword, .cmp, .r14, at(machine, vm.threshold));
        try a.jumpIf(.above_equal, apply_slow);
        try a.load(.dword, .r14, at(.rdi, @offsetOf(Code, "register_count")));
        try a.alu(.qword, .add, .r14, .r10);
        try a.aluMemory(.qword, .add, .r14, at(machine, vm.stack_top));
        try a.aluMemory(.qword, .cmp, .r14, at(machine, vm.stack_limit));
        try a.jumpIf(.above, apply_slow);
        try a.memoryImmediate(.dword, .cmp, at(machine, vm.depth), Vm.max_depth);
        try a.jumpIf(.above_equal, apply_slow);

        try a.toXmm(.xmm2, .r14);
        try a.load(.qword, .rsi, .{ .base = registers, .index = .rsi, .disp = 16 });
        try a.load(.qword, .r14, at(.rsp, 0));
        try a.aluImmediate(.dword, .add, .rdx, 1);
        try a.store(.dword, at(.r14, @offsetOf(Frame, "pc")), .rdx);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "return_address")), .rcx);
        try a.aluImmediate(.qword, .add, .r14, @sizeOf(Frame));
        try a.store(.qword, at(.rsp, 0), .r14);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "callee")), .r11);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "code")), .rdi);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "closure")), .r9);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "this")), .rsi);
        try a.storeWord(at(.r14, @offsetOf(Frame, "destination")), .r8);
        try g.initFrameDefaults();
        try a.load(.qword, .rcx, at(machine, vm.stack_top));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_top")), .rcx);
        try a.load(.qword, .rdx, at(machine, vm.stack_pointer));
        try a.lea(.rsi, .{ .base = .rdx, .index = .rcx, .scale = 3 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments")), .rsi);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments") + 8), .r10);
        const copy_done = try a.label();
        try a.testRegister(.qword, .r10, .r10);
        try a.jumpIf(.equal, copy_done);
        try a.immediate(.r8, 0);
        const copy_loop = try a.bound();
        try a.load(.qword, .r11, .{ .base = .rax, .index = .r8, .scale = 3 });
        try a.store(.qword, .{ .base = .rsi, .index = .r8, .scale = 3 }, .r11);
        try a.aluImmediate(.qword, .add, .r8, 1);
        try a.alu(.qword, .cmp, .r8, .r10);
        try a.jumpIf(.below, copy_loop);
        a.bind(copy_done);
        try a.lea(registers, .{ .base = .rsi, .index = .r10, .scale = 3 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "registers")), registers);
        try a.fromXmm(.rcx, .xmm2);
        try a.store(.qword, at(machine, vm.stack_top), .rcx);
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
        try a.load(.qword, .r11, at(.rdi, @offsetOf(Code, "call_entry")));
        try a.move(.qword, .rdi, .r10);
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        try a.jumpRegister(.r11);

        a.bind(apply_slow);
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        a.bind(slow);
        try g.begin(@intFromPtr(&support.call), l);
    }

    fn construct(g: *Generator, l: Labels) !void {
        const a = &g.a;
        const slow = try a.label();
        try a.testRegister(.qword, .r10, .r10);
        try a.jumpIf(.equal, slow);
        try a.load(.qword, .rax, .{ .base = registers, .index = .rsi });
        try a.alu(.qword, .xor, .rax, object_bits);
        try a.aluMemory(.qword, .cmp, .rax, at(.r10, @offsetOf(ConstructSite, "callee")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, at(.rax, @offsetOf(Object, "shape")));
        try a.aluMemory(.qword, .cmp, .r9, at(.r10, @offsetOf(ConstructSite, "callee_shape")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r9, at(.r10, @offsetOf(ConstructSite, "proto_offset")));
        try a.load(.qword, .r9, .{ .base = .rax, .index = .r9 });
        try a.aluMemory(.qword, .cmp, .r9, at(.r10, @offsetOf(ConstructSite, "expected_proto")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r11, at(machine, vm.allocated));
        try a.aluMemory(.qword, .cmp, .r11, at(machine, vm.threshold));
        try a.jumpIf(.above_equal, slow);
        try a.load(.dword, .r11, at(.r10, @offsetOf(ConstructSite, "register_count")));
        try a.aluMemory(.qword, .add, .r11, at(machine, vm.stack_top));
        try a.aluMemory(.qword, .cmp, .r11, at(machine, vm.stack_limit));
        try a.jumpIf(.above, slow);
        try a.memoryImmediate(.dword, .cmp, at(machine, vm.depth), Vm.max_depth);
        try a.jumpIf(.above_equal, slow);
        try a.toXmm(.xmm2, .r11);

        try g.allocCell(Object, .r9, .r11, slow);
        try a.clear(.xmm0);
        try g.zeroStruct(Object, .r9);
        try a.load(.qword, .r11, at(.r10, @offsetOf(ConstructSite, "instance_shape")));
        try a.store(.qword, at(.r9, @offsetOf(Object, "shape")), .r11);
        try a.lea(.r11, .{ .base = empty, .disp = -4 });
        try a.toXmm(.xmm1, .r11);
        try a.duplicate(.xmm1);
        comptime std.debug.assert(Object.inline_count == 4);
        try a.storeVector(at(.r9, @offsetOf(Object, "inline_slots")), .xmm1);
        try a.storeVector(at(.r9, @offsetOf(Object, "inline_slots") + 16), .xmm1);
        try a.storeByteImmediate(at(.r9, @offsetOf(Object, "extensible")), 1);
        try a.storeByteImmediate(at(.r9, @offsetOf(Object, "length_writable")), 1);
        try a.alu(.qword, .or_, .r9, object_bits);

        try a.load(.qword, .r14, at(.rsp, 0));
        try a.aluImmediate(.dword, .add, .rdx, 1);
        try a.store(.dword, at(.r14, @offsetOf(Frame, "pc")), .rdx);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "return_address")), .rcx);
        try a.aluImmediate(.qword, .add, .r14, @sizeOf(Frame));
        try a.store(.qword, at(.rsp, 0), .r14);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "callee")), .rax);
        try a.alu(.qword, .or_, .rax, object_bits);
        try a.load(.qword, .r11, at(.r10, @offsetOf(ConstructSite, "code")));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "code")), .r11);
        try a.load(.qword, .r11, at(.r10, @offsetOf(ConstructSite, "closure")));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "closure")), .r11);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "this")), .r9);
        try a.lea(.rsi, .{ .base = registers, .index = .rsi, .disp = 16 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments")), .rsi);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "arguments") + 8), .rdi);
        try a.storeWord(at(.r14, @offsetOf(Frame, "destination")), .r8);
        try g.initFrameDefaults();
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "is_construct")), 1);
        try a.store(.qword, at(.r14, @offsetOf(Frame, "new_target")), .rax);
        try a.load(.qword, .rcx, at(machine, vm.stack_top));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_top")), .rcx);
        try a.fromXmm(.r11, .xmm2);
        try a.store(.qword, at(machine, vm.stack_top), .r11);
        try a.load(.qword, .rdx, at(machine, vm.stack_pointer));
        try a.lea(registers, .{ .base = .rdx, .index = .rcx, .scale = 3 });
        try a.store(.qword, at(.r14, @offsetOf(Frame, "registers")), registers);
        try a.load(.qword, .rcx, at(machine, vm.realm));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "previous_realm")), .rcx);
        try a.load(.qword, .rcx, at(.r10, @offsetOf(ConstructSite, "realm")));
        try a.store(.qword, at(machine, vm.realm), .rcx);
        try a.load(.qword, .rcx, at(.r10, @offsetOf(ConstructSite, "upvalue_table")));
        try a.store(.qword, at(.r14, @offsetOf(Frame, "upvalue_table")), .rcx);
        try a.memoryImmediate(.dword, .add, at(machine, vm.depth), 1);
        try a.immediate(int_bits, @as(u64, int_tag) << 48);
        try a.load(.qword, .r11, at(.r10, @offsetOf(ConstructSite, "entry")));
        try a.jumpRegister(.r11);

        a.bind(slow);
        try a.move(.qword, .r8, .r10);
        try g.begin(@intFromPtr(&support.construct), l);
    }

    /// Expects a value for the base in rax, one for the key in rcx and the index of the instruction in r9.
    fn findIndex(g: *Generator, probe: Assembler.Label, helper_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        try a.move(.qword, .rdx, .rcx);
        try a.shift(.qword, .shr, .rdx, 48);
        try a.aluImmediate(.dword, .cmp, .rdx, string_tag);
        try a.jumpIf(.not_equal, slow);
        try a.move(.qword, .rdx, .rcx);
        try a.shift(.qword, .shl, .rdx, 16);
        try a.shift(.qword, .shr, .rdx, 16);
        try a.compareByte(at(.rdx, @offsetOf(String, "atom")), 0);
        try a.jumpIf(.equal, slow);
        try a.alu(.qword, .xor, .rax, object_bits);
        try a.move(.qword, .rdx, .rax);
        try a.shift(.qword, .shr, .rdx, 48);
        try a.jumpIf(.not_equal, slow);
        try a.move(.qword, .rdi, .rcx);
        try a.leaLabel(.r10, helper_label);
        try a.jump(probe);
        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    /// Looks in the table of recent lookups for the key in rdi of the object at rax, and goes to r10 if it is not there.
    /// `fills` says that rcx has the cache of the instruction.
    fn findProperty(g: *Generator, fills: bool, failed_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        const fits = try a.label();
        const own = try a.label();
        const near = try a.label();
        const found = try a.label();
        const accessor = try a.label();
        const acc_own = try a.label();
        const acc_near = try a.label();
        const acc_found = try a.label();
        const acc_has_getter = try a.label();
        const acc_failed = try a.label();
        const Lookup = Vm.Lookup;
        const Cache = bytecode.Cache;
        try a.loadExtended(.zero_byte, .rdx, at(.rax, @offsetOf(Object, "class")));
        comptime std.debug.assert(@backingInt(object.Class.object) == 0 and @backingInt(object.Class.array) == 1 and @backingInt(object.Class.function) == 2);
        try a.aluImmediate(.dword, .cmp, .rdx, 2);
        try a.jumpIf(.below_equal, fits);
        try a.aluImmediate(.dword, .cmp, .rdx, @backingInt(object.Class.platform));
        try a.jumpIf(.not_equal, slow);
        a.bind(fits);
        try a.load(.qword, .rdx, at(.rax, @offsetOf(Object, "shape")));
        try a.move(.qword, .rsi, .rdx);
        try a.shift(.qword, .shr, .rsi, 4);
        try a.move(.qword, .r8, .rdi);
        try a.shift(.qword, .shr, .r8, 3);
        try a.alu(.qword, .xor, .rsi, .r8);
        try a.immediate(.r8, Lookup.factor);
        try a.multiply(.qword, .rsi, .r8);
        try a.shift(.qword, .shr, .rsi, Lookup.shift);
        comptime std.debug.assert(@sizeOf(Lookup) == 32);
        try a.shift(.qword, .shl, .rsi, 5);
        try a.lea(.rsi, .{ .base = machine, .index = .rsi, .disp = @offsetOf(Vm, "lookups") });
        try a.aluMemory(.qword, .cmp, .rdx, at(.rsi, @offsetOf(Lookup, "shape")));
        try a.jumpIf(.not_equal, slow);
        try a.aluMemory(.qword, .cmp, .rdi, at(.rsi, @offsetOf(Lookup, "key")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.dword, .rdx, at(.rsi, @offsetOf(Lookup, "place")));
        try a.testRegister(.dword, .rdx, .rdx);
        try a.jumpIf(.sign, accessor);
        comptime std.debug.assert(@backingInt(Lookup.Place{ .slot = 0, .writable = false, .accessor = true }) == 1 << 31);
        try a.aluImmediate(.dword, .and_, .rdx, std.math.maxInt(u30));
        try a.load(.qword, .rdi, at(.rsi, @offsetOf(Lookup, "holder")));
        try a.testRegister(.qword, .rdi, .rdi);
        try a.jumpIf(.equal, own);
        try a.load(.dword, .rax, at(.rsi, @offsetOf(Lookup, "epoch")));
        try a.aluMemory(.dword, .cmp, .rax, at(machine, vm.prototype_epoch));
        try a.jumpIf(.not_equal, slow);
        try a.move(.qword, .rax, .rdi);
        a.bind(own);
        try a.aluImmediate(.dword, .cmp, .rdx, Object.inline_count);
        try a.jumpIf(.below, near);
        try a.load(.qword, .r8, at(.rax, @offsetOf(Object, "slots")));
        try a.lea(.r8, .{ .base = .r8, .index = .rdx, .scale = 3, .disp = -Object.inline_count * 8 });
        try a.jump(found);
        a.bind(near);
        try a.lea(.r8, .{ .base = .rax, .index = .rdx, .scale = 3, .disp = @offsetOf(Object, "inline_slots") });
        a.bind(found);
        try a.load(.qword, .rax, at(.r8, 0));
        try a.alu(.qword, .cmp, .rax, empty);
        try a.jumpIf(.equal, slow);
        if (fills) {
            const inherited = try a.label();
            const other = try a.label();
            try a.load(.qword, .r11, at(.rsi, @offsetOf(Lookup, "shape")));
            try a.load(.dword, .rsi, at(.rsi, @offsetOf(Lookup, "epoch")));
            try a.store(.qword, at(.rcx, @offsetOf(Cache, "shape")), .r11);
            try a.store(.qword, at(.rcx, @offsetOf(Cache, "holder")), .rdi);
            try a.store(.dword, at(.rcx, @offsetOf(Cache, "slot")), .rdx);
            try a.store(.dword, at(.rcx, @offsetOf(Cache, "epoch")), .rsi);
            try a.testRegister(.qword, .rdi, .rdi);
            try a.jumpIf(.not_equal, inherited);
            try a.memoryImmediate(.qword, .cmp, at(.rcx, @offsetOf(Cache, "quick_shape")), 0);
            try a.jumpIf(.not_equal, other);
            try a.aluMemory(.dword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "quick_slot")));
            try a.jumpIf(.not_equal, other);
            try a.store(.qword, at(.rcx, @offsetOf(Cache, "quick_shape")), .r11);
            a.bind(other);
            try a.ret();
            a.bind(inherited);
            try a.memoryImmediate(.qword, .cmp, at(.rcx, @offsetOf(Cache, "quick_shape")), 0);
            try a.jumpIf(.not_equal, other);
            comptime std.debug.assert(@as(i32, @bitCast(@as(u32, Cache.inherited))) == -2);
            try a.memoryImmediate(.dword, .cmp, at(.rcx, @offsetOf(Cache, "quick_slot")), -2);
            try a.jumpIf(.not_equal, other);
            try a.store(.qword, at(.rcx, @offsetOf(Cache, "quick_place")), .r8);
            try a.store(.dword, at(.rcx, @offsetOf(Cache, "quick_epoch")), .rsi);
            try a.store(.qword, at(.rcx, @offsetOf(Cache, "quick_shape")), .r11);
        }
        try a.ret();

        a.bind(accessor);
        try a.move(.qword, .r11, .rax);
        try a.aluImmediate(.dword, .and_, .rdx, std.math.maxInt(u30));
        try a.load(.qword, .rdi, at(.rsi, @offsetOf(Lookup, "holder")));
        try a.testRegister(.qword, .rdi, .rdi);
        try a.jumpIf(.equal, acc_own);
        try a.load(.dword, .rax, at(.rsi, @offsetOf(Lookup, "epoch")));
        try a.aluMemory(.dword, .cmp, .rax, at(machine, vm.prototype_epoch));
        try a.jumpIf(.not_equal, slow);
        try a.move(.qword, .rax, .rdi);
        a.bind(acc_own);
        try a.aluImmediate(.dword, .cmp, .rdx, Object.inline_count);
        try a.jumpIf(.below, acc_near);
        try a.load(.qword, .r8, at(.rax, @offsetOf(Object, "slots")));
        try a.load(.qword, .r8, .{ .base = .r8, .index = .rdx, .scale = 3, .disp = -Object.inline_count * 8 });
        try a.jump(acc_found);
        a.bind(acc_near);
        try a.load(.qword, .r8, .{ .base = .rax, .index = .rdx, .scale = 3, .disp = @offsetOf(Object, "inline_slots") });
        a.bind(acc_found);
        try a.shift(.qword, .shl, .r8, 16);
        try a.shift(.qword, .shr, .r8, 16);
        try a.load(.qword, .rcx, at(.r8, @offsetOf(object.Accessor, "getter")));
        try a.testRegister(.qword, .rcx, .rcx);
        try a.jumpIf(.not_equal, acc_has_getter);
        try a.lea(.rax, .{ .base = empty, .disp = -4 });
        try a.ret();
        const acc_js_getter = try a.label();
        const acc_entered = try a.label();
        a.bind(acc_has_getter);
        try a.compareByte(at(.rcx, @offsetOf(Object, "class")), @backingInt(object.Class.native_function));
        try a.jumpIf(.not_equal, acc_js_getter);
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .rdi, machine);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.move(.qword, .rdx, .r9);
        try a.move(.qword, .r8, .r11);
        try a.alu(.qword, .or_, .r8, object_bits);
        try callZig(a, @intFromPtr(&support.callNativeGetter));
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, acc_failed);
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();

        a.bind(acc_js_getter);
        try a.compareByte(at(.rcx, @offsetOf(Object, "class")), @backingInt(object.Class.function));
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .r8, .rcx);
        try a.move(.qword, .rdi, machine);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.move(.qword, .rdx, .r9);
        try a.load(.qword, .rcx, at(.rsp, 8));
        try a.move(.qword, .r9, .r11);
        try a.alu(.qword, .or_, .r9, object_bits);
        try callZig(a, @intFromPtr(&support.callJsGetter));
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, acc_failed);
        try a.aluImmediate(.qword, .cmp, .rax, -2);
        try a.jumpIf(.equal, acc_entered);
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();
        a.bind(acc_entered);
        try a.aluImmediate(.qword, .add, .rsp, 16);
        try a.load(.qword, .rcx, at(.rsp, 0));
        try a.aluImmediate(.qword, .add, .rcx, @sizeOf(Frame));
        try a.store(.qword, at(.rsp, 0), .rcx);
        try a.load(.qword, registers, at(.rcx, @offsetOf(Frame, "registers")));
        try a.load(.qword, .rax, at(machine, vm.target));
        try a.jumpRegister(.rax);

        a.bind(acc_failed);
        try a.aluImmediate(.qword, .add, .rsp, 16);
        try a.jump(failed_label);

        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jumpRegister(.r10);
    }

    /// Looks in `vm.lookups` for an own writable data slot or native setter for `rcx.key` on object `rsi`, storing `rax`.
    fn findStore(g: *Generator, helper_label: Assembler.Label, failed_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        const fits = try a.label();
        const near = try a.label();
        const stored = try a.label();
        const other = try a.label();
        const setter = try a.label();
        const set_own = try a.label();
        const set_near = try a.label();
        const set_found = try a.label();
        const set_failed = try a.label();
        const Lookup = Vm.Lookup;
        const Cache = bytecode.Cache;
        try a.loadExtended(.zero_byte, .rdx, at(.rsi, @offsetOf(Object, "class")));
        comptime std.debug.assert(@backingInt(object.Class.object) == 0 and @backingInt(object.Class.array) == 1 and @backingInt(object.Class.function) == 2);
        try a.aluImmediate(.dword, .cmp, .rdx, 2);
        try a.jumpIf(.below_equal, fits);
        try a.aluImmediate(.dword, .cmp, .rdx, @backingInt(object.Class.platform));
        try a.jumpIf(.not_equal, slow);
        a.bind(fits);
        try a.load(.qword, .rdi, at(.rcx, @offsetOf(Cache, "key")));
        try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "shape")));
        try a.move(.qword, .r10, .rdx);
        try a.shift(.qword, .shr, .r10, 4);
        try a.move(.qword, .r8, .rdi);
        try a.shift(.qword, .shr, .r8, 3);
        try a.alu(.qword, .xor, .r10, .r8);
        try a.immediate(.r8, Lookup.factor);
        try a.multiply(.qword, .r10, .r8);
        try a.shift(.qword, .shr, .r10, Lookup.shift);
        comptime std.debug.assert(@sizeOf(Lookup) == 32);
        try a.shift(.qword, .shl, .r10, 5);
        try a.lea(.r10, .{ .base = machine, .index = .r10, .disp = @offsetOf(Vm, "lookups") });
        try a.aluMemory(.qword, .cmp, .rdx, at(.r10, @offsetOf(Lookup, "shape")));
        try a.jumpIf(.not_equal, slow);
        try a.aluMemory(.qword, .cmp, .rdi, at(.r10, @offsetOf(Lookup, "key")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.dword, .r8, at(.r10, @offsetOf(Lookup, "place")));
        try a.testRegister(.dword, .r8, .r8);
        try a.jumpIf(.sign, setter);
        try a.memoryImmediate(.qword, .cmp, at(.r10, @offsetOf(Lookup, "holder")), 0);
        try a.jumpIf(.not_equal, slow);
        try a.move(.dword, .r11, .r8);
        try a.shift(.dword, .shr, .r11, 30);
        comptime std.debug.assert(@backingInt(Lookup.Place{ .slot = 0, .writable = true, .accessor = false }) == 1 << 30);
        try a.aluImmediate(.dword, .cmp, .r11, 1);
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.dword, .and_, .r8, std.math.maxInt(u30));
        try a.aluImmediate(.dword, .cmp, .r8, Object.inline_count);
        try a.jumpIf(.below, near);
        try a.load(.qword, .r11, at(.rsi, @offsetOf(Object, "slots")));
        try a.store(.qword, .{ .base = .r11, .index = .r8, .scale = 3, .disp = -Object.inline_count * 8 }, .rax);
        try a.jump(stored);
        a.bind(near);
        try a.store(.qword, .{ .base = .rsi, .index = .r8, .scale = 3, .disp = @offsetOf(Object, "inline_slots") }, .rax);
        a.bind(stored);
        try a.store(.qword, at(.rcx, @offsetOf(Cache, "shape")), .rdx);
        try a.storeImmediate(.qword, at(.rcx, @offsetOf(Cache, "holder")), 0);
        try a.storeImmediate(.qword, at(.rcx, @offsetOf(Cache, "next_shape")), 0);
        try a.store(.dword, at(.rcx, @offsetOf(Cache, "slot")), .r8);
        try a.memoryImmediate(.qword, .cmp, at(.rcx, @offsetOf(Cache, "quick_shape")), 0);
        try a.jumpIf(.not_equal, other);
        try a.aluMemory(.dword, .cmp, .r8, at(.rcx, @offsetOf(Cache, "quick_slot")));
        try a.jumpIf(.not_equal, other);
        try a.store(.qword, at(.rcx, @offsetOf(Cache, "quick_shape")), .rdx);
        a.bind(other);
        try a.ret();

        a.bind(setter);
        try a.aluImmediate(.dword, .and_, .r8, std.math.maxInt(u30));
        try a.load(.qword, .rdi, at(.r10, @offsetOf(Lookup, "holder")));
        try a.testRegister(.qword, .rdi, .rdi);
        try a.jumpIf(.equal, set_own);
        try a.load(.dword, .r11, at(.r10, @offsetOf(Lookup, "epoch")));
        try a.aluMemory(.dword, .cmp, .r11, at(machine, vm.prototype_epoch));
        try a.jumpIf(.not_equal, slow);
        try a.jump(set_near);
        a.bind(set_own);
        try a.move(.qword, .rdi, .rsi);
        a.bind(set_near);
        const set_inline = try a.label();
        try a.aluImmediate(.dword, .cmp, .r8, Object.inline_count);
        try a.jumpIf(.below, set_inline);
        try a.load(.qword, .r11, at(.rdi, @offsetOf(Object, "slots")));
        try a.load(.qword, .r11, .{ .base = .r11, .index = .r8, .scale = 3, .disp = -Object.inline_count * 8 });
        try a.jump(set_found);
        a.bind(set_inline);
        try a.load(.qword, .r11, .{ .base = .rdi, .index = .r8, .scale = 3, .disp = @offsetOf(Object, "inline_slots") });
        a.bind(set_found);
        try a.shift(.qword, .shl, .r11, 16);
        try a.shift(.qword, .shr, .r11, 16);
        try a.load(.qword, .rcx, at(.r11, @offsetOf(object.Accessor, "setter")));
        try a.testRegister(.qword, .rcx, .rcx);
        try a.jumpIf(.equal, slow);
        try a.compareByte(at(.rcx, @offsetOf(Object, "class")), @backingInt(object.Class.native_function));
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .rdx, .r9);
        try a.move(.qword, .r9, .rax);
        try a.move(.qword, .r8, .rsi);
        try a.alu(.qword, .or_, .r8, object_bits);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.move(.qword, .rdi, machine);
        try callZig(a, @intFromPtr(&support.callNativeSetter));
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, set_failed);
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();
        a.bind(set_failed);
        try a.aluImmediate(.qword, .add, .rsp, 16);
        try a.jump(failed_label);

        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    /// Expects base Value in rax, key Value in rcx, value in rdx, instruction index in r9.
    fn findStoreIndex(g: *Generator, helper_label: Assembler.Label, failed_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        const fits = try a.label();
        const near = try a.label();
        const setter = try a.label();
        const set_own = try a.label();
        const set_near = try a.label();
        const set_inline = try a.label();
        const set_found = try a.label();
        const set_failed = try a.label();
        const Lookup = Vm.Lookup;
        try a.move(.qword, .r8, .rcx);
        try a.shift(.qword, .shr, .r8, 48);
        try a.aluImmediate(.dword, .cmp, .r8, string_tag);
        try a.jumpIf(.not_equal, slow);
        try a.move(.qword, .r8, .rcx);
        try a.shift(.qword, .shl, .r8, 16);
        try a.shift(.qword, .shr, .r8, 16);
        try a.compareByte(at(.r8, @offsetOf(String, "atom")), 0);
        try a.jumpIf(.equal, slow);
        try a.move(.qword, .rsi, .rax);
        try a.alu(.qword, .xor, .rsi, object_bits);
        try a.move(.qword, .r8, .rsi);
        try a.shift(.qword, .shr, .r8, 48);
        try a.jumpIf(.not_equal, slow);
        try a.loadExtended(.zero_byte, .r8, at(.rsi, @offsetOf(Object, "class")));
        comptime std.debug.assert(@backingInt(object.Class.object) == 0 and @backingInt(object.Class.array) == 1 and @backingInt(object.Class.function) == 2);
        try a.aluImmediate(.dword, .cmp, .r8, 2);
        try a.jumpIf(.below_equal, fits);
        try a.aluImmediate(.dword, .cmp, .r8, @backingInt(object.Class.platform));
        try a.jumpIf(.not_equal, slow);
        a.bind(fits);
        try a.move(.qword, .rax, .rdx);
        try a.move(.qword, .rdi, .rcx);
        try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "shape")));
        try a.move(.qword, .r10, .rdx);
        try a.shift(.qword, .shr, .r10, 4);
        try a.move(.qword, .r8, .rdi);
        try a.shift(.qword, .shr, .r8, 3);
        try a.alu(.qword, .xor, .r10, .r8);
        try a.immediate(.r8, Lookup.factor);
        try a.multiply(.qword, .r10, .r8);
        try a.shift(.qword, .shr, .r10, Lookup.shift);
        comptime std.debug.assert(@sizeOf(Lookup) == 32);
        try a.shift(.qword, .shl, .r10, 5);
        try a.lea(.r10, .{ .base = machine, .index = .r10, .disp = @offsetOf(Vm, "lookups") });
        try a.aluMemory(.qword, .cmp, .rdx, at(.r10, @offsetOf(Lookup, "shape")));
        try a.jumpIf(.not_equal, slow);
        try a.aluMemory(.qword, .cmp, .rdi, at(.r10, @offsetOf(Lookup, "key")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.dword, .r8, at(.r10, @offsetOf(Lookup, "place")));
        try a.testRegister(.dword, .r8, .r8);
        try a.jumpIf(.sign, setter);
        try a.memoryImmediate(.qword, .cmp, at(.r10, @offsetOf(Lookup, "holder")), 0);
        try a.jumpIf(.not_equal, slow);
        try a.move(.dword, .r11, .r8);
        try a.shift(.dword, .shr, .r11, 30);
        try a.aluImmediate(.dword, .cmp, .r11, 1);
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.dword, .and_, .r8, std.math.maxInt(u30));
        try a.aluImmediate(.dword, .cmp, .r8, Object.inline_count);
        try a.jumpIf(.below, near);
        try a.load(.qword, .r11, at(.rsi, @offsetOf(Object, "slots")));
        try a.store(.qword, .{ .base = .r11, .index = .r8, .scale = 3, .disp = -Object.inline_count * 8 }, .rax);
        try a.ret();
        a.bind(near);
        try a.store(.qword, .{ .base = .rsi, .index = .r8, .scale = 3, .disp = @offsetOf(Object, "inline_slots") }, .rax);
        try a.ret();

        a.bind(setter);
        try a.aluImmediate(.dword, .and_, .r8, std.math.maxInt(u30));
        try a.load(.qword, .rdi, at(.r10, @offsetOf(Lookup, "holder")));
        try a.testRegister(.qword, .rdi, .rdi);
        try a.jumpIf(.equal, set_own);
        try a.load(.dword, .r11, at(.r10, @offsetOf(Lookup, "epoch")));
        try a.aluMemory(.dword, .cmp, .r11, at(machine, vm.prototype_epoch));
        try a.jumpIf(.not_equal, slow);
        try a.jump(set_near);
        a.bind(set_own);
        try a.move(.qword, .rdi, .rsi);
        a.bind(set_near);
        try a.aluImmediate(.dword, .cmp, .r8, Object.inline_count);
        try a.jumpIf(.below, set_inline);
        try a.load(.qword, .r11, at(.rdi, @offsetOf(Object, "slots")));
        try a.load(.qword, .r11, .{ .base = .r11, .index = .r8, .scale = 3, .disp = -Object.inline_count * 8 });
        try a.jump(set_found);
        a.bind(set_inline);
        try a.load(.qword, .r11, .{ .base = .rdi, .index = .r8, .scale = 3, .disp = @offsetOf(Object, "inline_slots") });
        a.bind(set_found);
        try a.shift(.qword, .shl, .r11, 16);
        try a.shift(.qword, .shr, .r11, 16);
        try a.load(.qword, .rcx, at(.r11, @offsetOf(object.Accessor, "setter")));
        try a.testRegister(.qword, .rcx, .rcx);
        try a.jumpIf(.equal, slow);
        try a.compareByte(at(.rcx, @offsetOf(Object, "class")), @backingInt(object.Class.native_function));
        try a.jumpIf(.not_equal, slow);
        try a.aluImmediate(.qword, .sub, .rsp, 8);
        try a.move(.qword, .rdx, .r9);
        try a.move(.qword, .r9, .rax);
        try a.move(.qword, .r8, .rsi);
        try a.alu(.qword, .or_, .r8, object_bits);
        try a.load(.qword, .rsi, at(.rsp, 16));
        try a.move(.qword, .rdi, machine);
        try callZig(a, @intFromPtr(&support.callNativeSetter));
        try a.aluImmediate(.qword, .cmp, .rax, -1);
        try a.jumpIf(.equal, set_failed);
        try a.aluImmediate(.qword, .add, .rsp, 8);
        try a.ret();
        a.bind(set_failed);
        try a.aluImmediate(.qword, .add, .rsp, 16);
        try a.jump(failed_label);

        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    fn findStringProperty(g: *Generator, helper_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        const near = try a.label();
        const found = try a.label();
        const Lookup = Vm.Lookup;
        const Cache = bytecode.Cache;
        try a.load(.qword, .rax, at(machine, vm.realm));
        try a.load(.qword, .rax, at(.rax, @offsetOf(Realm, "intrinsics") + @backingInt(Realm.Intrinsic.string_prototype) * 8));
        try a.load(.qword, .rdi, at(.rcx, @offsetOf(Cache, "key")));
        try a.load(.qword, .rdx, at(.rax, @offsetOf(Object, "shape")));
        try a.move(.qword, .rsi, .rdx);
        try a.shift(.qword, .shr, .rsi, 4);
        try a.move(.qword, .r8, .rdi);
        try a.shift(.qword, .shr, .r8, 3);
        try a.alu(.qword, .xor, .rsi, .r8);
        try a.immediate(.r8, Lookup.factor);
        try a.multiply(.qword, .rsi, .r8);
        try a.shift(.qword, .shr, .rsi, Lookup.shift);
        try a.shift(.qword, .shl, .rsi, 5);
        try a.lea(.rsi, .{ .base = machine, .index = .rsi, .disp = @offsetOf(Vm, "lookups") });
        try a.aluMemory(.qword, .cmp, .rdx, at(.rsi, @offsetOf(Lookup, "shape")));
        try a.jumpIf(.not_equal, slow);
        try a.aluMemory(.qword, .cmp, .rdi, at(.rsi, @offsetOf(Lookup, "key")));
        try a.jumpIf(.not_equal, slow);
        try a.memoryImmediate(.qword, .cmp, at(.rsi, @offsetOf(Lookup, "holder")), 0);
        try a.jumpIf(.not_equal, slow);
        try a.load(.dword, .rdx, at(.rsi, @offsetOf(Lookup, "place")));
        try a.testRegister(.dword, .rdx, .rdx);
        try a.jumpIf(.sign, slow);
        try a.aluImmediate(.dword, .and_, .rdx, std.math.maxInt(u30));
        try a.aluImmediate(.dword, .cmp, .rdx, Object.inline_count);
        try a.jumpIf(.below, near);
        try a.load(.qword, .r8, at(.rax, @offsetOf(Object, "slots")));
        try a.load(.qword, .rax, .{ .base = .r8, .index = .rdx, .scale = 3, .disp = -Object.inline_count * 8 });
        try a.jump(found);
        a.bind(near);
        try a.load(.qword, .rax, .{ .base = .rax, .index = .rdx, .scale = 3, .disp = @offsetOf(Object, "inline_slots") });
        a.bind(found);
        try a.alu(.qword, .cmp, .rax, empty);
        try a.jumpIf(.equal, slow);
        try a.ret();
        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    fn initFrameDefaults(g: *Generator) !void {
        const a = &g.a;
        try a.storeImmediate(.dword, at(.r14, @offsetOf(Frame, "pc")), 0);
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "is_entry")), 0);
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "is_construct")), 0);
        try a.storeByteImmediate(at(.r14, @offsetOf(Frame, "resume_mode")), 0);
        if (comptime @offsetOf(Frame, "upvalues") == @offsetOf(Frame, "generator") + 8) {
            try a.clear(.xmm0);
            try a.storeVector(at(.r14, @offsetOf(Frame, "generator")), .xmm0);
        } else {
            try a.storeImmediate(.qword, at(.r14, @offsetOf(Frame, "generator")), 0);
            try a.storeImmediate(.qword, at(.r14, @offsetOf(Frame, "upvalues")), 0);
        }
        try a.lea(.rcx, .{ .base = empty, .disp = -4 });
        if (comptime @offsetOf(Frame, "resume_value") == @offsetOf(Frame, "new_target") + 8) {
            try a.toXmm(.xmm1, .rcx);
            try a.duplicate(.xmm1);
            try a.storeVector(at(.r14, @offsetOf(Frame, "new_target")), .xmm1);
        } else {
            try a.store(.qword, at(.r14, @offsetOf(Frame, "new_target")), .rcx);
            try a.store(.qword, at(.r14, @offsetOf(Frame, "resume_value")), .rcx);
        }
    }

    fn allocCell(g: *Generator, comptime T: type, dest: Assembler.Reg, scratch: Assembler.Reg, slow: Assembler.Label) !void {
        const a = &g.a;
        const try_bump = try a.label();
        const done = try a.label();
        const cls = Heap.classOf(T);
        const sz = Heap.cellSize(T);
        const kind = Heap.kindOf(T);
        const free_list_off = @offsetOf(Vm, "heap") + @offsetOf(Heap, "free_lists") + cls * 8;
        const open_ptr_off = @offsetOf(Vm, "heap") + @offsetOf(Heap, "open_ptr") + cls * 8;
        const open_end_off = @offsetOf(Vm, "heap") + @offsetOf(Heap, "open_end") + cls * 8;
        const open_blk_off = @offsetOf(Vm, "heap") + @offsetOf(Heap, "open") + cls * 8;
        try a.load(.qword, dest, at(machine, free_list_off));
        try a.testRegister(.qword, dest, dest);
        try a.jumpIf(.equal, try_bump);
        try a.load(.qword, scratch, at(dest, 0));
        try a.store(.qword, at(machine, free_list_off), scratch);
        try a.memoryImmediate(.qword, .add, at(machine, vm.allocated), @intCast(sz));
        try a.storeImmediate(.qword, .{ .base = dest, .disp = -8 }, kind);
        try a.jump(done);

        a.bind(try_bump);
        try a.load(.qword, dest, at(machine, open_ptr_off));
        try a.aluMemory(.qword, .cmp, dest, at(machine, open_end_off));
        try a.jumpIf(.above_equal, slow);
        try a.lea(scratch, at(dest, sz));
        try a.store(.qword, at(machine, open_ptr_off), scratch);
        try a.load(.qword, scratch, at(machine, open_blk_off));
        try a.memoryImmediate(.dword, .add, at(scratch, @offsetOf(Heap.Block, "count")), 1);
        try a.memoryImmediate(.qword, .add, at(machine, vm.allocated), @intCast(sz));
        try a.storeImmediate(.qword, at(dest, 0), kind);
        try a.aluImmediate(.qword, .add, dest, 8);
        a.bind(done);
    }

    fn zeroStruct(g: *Generator, comptime T: type, base: Assembler.Reg) !void {
        const a = &g.a;
        comptime std.debug.assert(@sizeOf(T) % 8 == 0);
        comptime var off: usize = 0;
        inline while (off + 16 <= @sizeOf(T)) : (off += 16) {
            try a.storeVector(at(base, off), .xmm0);
        }
        if (comptime off + 8 <= @sizeOf(T)) {
            try a.storeImmediate(.qword, at(base, off), 0);
        }
    }

    fn newObject(g: *Generator, helper_label: Assembler.Label, comptime proto: Realm.Intrinsic, comptime class: object.Class) !void {
        const a = &g.a;
        const slow = try a.label();
        try a.load(.qword, .r8, at(machine, vm.realm));
        try a.load(.qword, .r8, at(.r8, @offsetOf(Realm, "intrinsics") + @backingInt(proto) * 8));
        try a.load(.qword, .r8, at(.r8, @offsetOf(Object, "child_shape")));
        try a.testRegister(.qword, .r8, .r8);
        try a.jumpIf(.equal, slow);
        try g.allocCell(Object, .rax, .rcx, slow);
        try a.clear(.xmm0);
        try g.zeroStruct(Object, .rax);
        try a.store(.qword, at(.rax, @offsetOf(Object, "shape")), .r8);
        if (class != .object) try a.storeByteImmediate(at(.rax, @offsetOf(Object, "class")), @backingInt(class));
        try a.lea(.rcx, .{ .base = empty, .disp = -4 });
        try a.toXmm(.xmm1, .rcx);
        try a.duplicate(.xmm1);
        comptime std.debug.assert(Object.inline_count == 4);
        try a.storeVector(at(.rax, @offsetOf(Object, "inline_slots")), .xmm1);
        try a.storeVector(at(.rax, @offsetOf(Object, "inline_slots") + 16), .xmm1);
        try a.storeByteImmediate(at(.rax, @offsetOf(Object, "extensible")), 1);
        try a.storeByteImmediate(at(.rax, @offsetOf(Object, "length_writable")), 1);
        try a.alu(.qword, .or_, .rax, object_bits);
        try a.ret();
        a.bind(slow);
        try a.jump(helper_label);
    }

    /// Expects *Code in rdi, has_prototype (0 or 1) in rsi, and instruction index in r9.
    fn closure(g: *Generator, helper_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        const not_arrow = try a.label();
        try a.load(.qword, .r10, at(machine, vm.realm));
        try a.load(.qword, .r11, at(.r10, @offsetOf(Realm, "intrinsics") + @backingInt(Realm.Intrinsic.function_prototype) * 8));
        try a.load(.qword, .r11, at(.r11, @offsetOf(Object, "child_shape")));
        try a.testRegister(.qword, .r11, .r11);
        try a.jumpIf(.equal, slow);
        comptime std.debug.assert(@sizeOf(Vm.Growth) == 16);
        try a.move(.qword, .rcx, .rsi);
        try a.shift(.qword, .shl, .rcx, 4);
        try a.lea(.rcx, .{ .base = machine, .index = .rcx, .disp = @offsetOf(Vm, "function_shapes") });
        try a.aluMemory(.qword, .cmp, .r11, at(.rcx, @offsetOf(Vm.Growth, "from")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r11, at(.rcx, @offsetOf(Vm.Growth, "to")));

        try g.allocCell(Closure, .r8, .rcx, slow);
        try a.clear(.xmm0);
        try g.zeroStruct(Closure, .r8);
        try a.store(.qword, at(.r8, @offsetOf(Closure, "code")), .rdi);
        try a.store(.qword, at(.r8, @offsetOf(Closure, "realm")), .r10);
        try a.load(.qword, .rcx, at(.rsp, 8));
        try a.load(.qword, .rcx, at(.rcx, @offsetOf(Frame, "closure")));
        try a.load(.qword, .rdx, at(.rcx, @offsetOf(Closure, "module")));
        try a.store(.qword, at(.r8, @offsetOf(Closure, "module")), .rdx);
        try a.compareByte(at(.rdi, @offsetOf(Code, "kind")), @backingInt(Code.Kind.arrow));
        try a.jumpIf(.not_equal, not_arrow);
        try a.load(.qword, .rdx, at(.rcx, @offsetOf(Closure, "home")));
        try a.store(.qword, at(.r8, @offsetOf(Closure, "home")), .rdx);
        a.bind(not_arrow);

        try g.allocCell(Object, .rax, .rcx, slow);
        try g.zeroStruct(Object, .rax);
        try a.store(.qword, at(.rax, @offsetOf(Object, "shape")), .r11);
        try a.storeByteImmediate(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.function));
        try a.storeByteImmediate(at(.rax, @offsetOf(Object, "callable")), 1);
        try a.storeByteImmediate(at(.rax, @offsetOf(Object, "extensible")), 1);
        try a.storeByteImmediate(at(.rax, @offsetOf(Object, "length_writable")), 1);
        try a.store(.qword, at(.rax, g.cell), .r8);
        if (comptime @sizeOf(Object.Data) > 16) {
            var sample: Object.Data = .{ .cell = @ptrFromInt(8) };
            for (std.mem.asBytes(&sample)[16..], 0..) |b, idx| {
                if (b != 0) try a.storeByteImmediate(at(.rax, @offsetOf(Object, "data") + 16 + idx), b);
            }
        }
        try a.loadExtended(.zero_word, .rcx, at(.rdi, @offsetOf(Code, "length")));
        try a.alu(.qword, .or_, .rcx, int_bits);
        try a.store(.qword, at(.rax, @offsetOf(Object, "inline_slots")), .rcx);
        try a.load(.qword, .rcx, at(.rdi, @offsetOf(Code, "name")));
        try a.immediate(.rdx, @as(u64, string_tag) << 48);
        try a.alu(.qword, .or_, .rcx, .rdx);
        try a.store(.qword, at(.rax, @offsetOf(Object, "inline_slots") + 8), .rcx);
        try a.lea(.rcx, .{ .base = empty, .disp = -4 });
        try a.store(.qword, at(.rax, @offsetOf(Object, "inline_slots") + 24), .rcx);
        try a.testRegister(.dword, .rsi, .rsi);
        try a.moveIf(.not_equal, .rcx, empty);
        try a.store(.qword, at(.rax, @offsetOf(Object, "inline_slots") + 16), .rcx);
        try a.alu(.qword, .or_, .rax, object_bits);
        try a.ret();
        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    /// Expects ForIn cell Value in rax and instruction index in r9. Returns next key or Value.empty in rax.
    fn forInNext(g: *Generator, helper_label: Assembler.Label) !void {
        const a = &g.a;
        const slow = try a.label();
        const done = try a.label();
        const ForIn = generator.ForIn;
        const Shape = object.Shape;
        const Entry = object.Entry;
        const PropertyTable = object.PropertyTable;
        comptime std.debug.assert(@sizeOf(Entry) == 16);
        comptime std.debug.assert(@offsetOf(std.ArrayList(Entry), "items") == 0);
        comptime std.debug.assert(@as(u8, @bitCast(object.Flags{ .enumerable = true })) == 2);
        try a.move(.qword, .rsi, .rax);
        try a.shift(.qword, .shl, .rsi, 16);
        try a.shift(.qword, .shr, .rsi, 16);
        try a.compareByte(at(.rsi, @offsetOf(ForIn, "uses_shape")), 0);
        try a.jumpIf(.equal, slow);
        try a.load(.qword, .rdx, at(.rsi, @offsetOf(ForIn, "object")));
        try a.load(.qword, .rcx, at(.rsi, @offsetOf(ForIn, "shape")));
        try a.aluMemory(.qword, .cmp, .rcx, at(.rdx, @offsetOf(Object, "shape")));
        try a.jumpIf(.not_equal, slow);
        try a.load(.qword, .r8, at(.rsi, @offsetOf(ForIn, "index")));
        try a.load(.qword, .rdi, at(.rsi, @offsetOf(ForIn, "own")));
        try a.load(.qword, .rdx, at(.rcx, @offsetOf(Shape, "table")));
        try a.load(.qword, .rdx, at(.rdx, @offsetOf(PropertyTable, "entries")));
        const loop = try a.bound();
        try a.alu(.qword, .cmp, .r8, .rdi);
        try a.jumpIf(.above_equal, done);
        try a.move(.qword, .rcx, .r8);
        try a.shift(.qword, .shl, .rcx, 4);
        try a.alu(.qword, .add, .rcx, .rdx);
        try a.aluImmediate(.qword, .add, .r8, 1);
        try a.loadExtended(.zero_byte, .r10, at(.rcx, @offsetOf(Entry, "flags")));
        try a.aluImmediate(.dword, .and_, .r10, 2);
        try a.jumpIf(.equal, loop);
        try a.load(.qword, .rax, at(.rcx, @offsetOf(Entry, "key")));
        try a.move(.qword, .r10, .rax);
        try a.shift(.qword, .shr, .r10, 48);
        try a.aluImmediate(.dword, .cmp, .r10, string_tag);
        try a.jumpIf(.not_equal, loop);
        try a.store(.qword, at(.rsi, @offsetOf(ForIn, "index")), .r8);
        try a.ret();
        a.bind(done);
        try a.store(.qword, at(.rsi, @offsetOf(ForIn, "index")), .r8);
        try a.move(.qword, .rax, empty);
        try a.ret();
        a.bind(slow);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    fn typeOf(g: *Generator, helper_label: Assembler.Label) !void {
        const a = &g.a;
        const other = try a.label();
        const is_string = try a.label();
        const is_object = try a.label();
        const is_function = try a.label();
        const names = @offsetOf(Vm, "names");
        try a.move(.qword, .rdx, .rax);
        try a.shift(.qword, .shr, .rdx, 48);
        try a.aluImmediate(.dword, .cmp, .rdx, string_tag);
        try a.jumpIf(.equal, is_string);
        try a.aluImmediate(.dword, .cmp, .rdx, object_tag);
        try a.jumpIf(.equal, is_object);
        try a.jumpIf(.above, other);
        try a.load(.qword, .rax, at(machine, names + @as(usize, @backingInt(Vm.Name.number)) * @sizeOf(Value)));
        try a.ret();
        a.bind(is_string);
        try a.load(.qword, .rax, at(machine, names + @as(usize, @backingInt(Vm.Name.string)) * @sizeOf(Value)));
        try a.ret();
        a.bind(is_object);
        try a.alu(.qword, .xor, .rax, object_bits);
        try a.compareByte(at(.rax, @offsetOf(Object, "callable")), 0);
        try a.jumpIf(.not_equal, is_function);
        try a.load(.qword, .rax, at(machine, names + @as(usize, @backingInt(Vm.Name.object)) * @sizeOf(Value)));
        try a.ret();
        a.bind(is_function);
        try a.load(.qword, .rax, at(machine, names + @as(usize, @backingInt(Vm.Name.function)) * @sizeOf(Value)));
        try a.ret();
        a.bind(other);
        try a.move(.qword, .rdx, .r9);
        try a.jump(helper_label);
    }

    const View = typed_array.View;
    const Buffer = typed_array.Buffer;

    fn elementAddress(g: *Generator, fail: Assembler.Label) !void {
        const a = &g.a;
        try a.load(.qword, .rsi, at(.rax, g.cell));
        try a.aluMemory(.qword, .cmp, .rcx, at(.rsi, @offsetOf(View, "count")));
        try a.jumpIf(.above_equal, fail);
        try a.load(.qword, .rdi, at(.rsi, @offsetOf(View, "buf")));
        try a.compareByte(at(.rdi, @offsetOf(Buffer, "detached")), 0);
        try a.jumpIf(.not_equal, fail);
        try a.load(.qword, .r8, at(.rsi, @offsetOf(View, "data")));
        try a.loadExtended(.zero_byte, .rsi, at(.rsi, @offsetOf(View, "kind")));
    }

    const order = [_]typed_array.Kind{ .float64, .int32, .uint8, .uint8_clamped, .float32, .uint32, .uint16, .int16, .int8 };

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
