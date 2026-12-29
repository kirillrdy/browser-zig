const std = @import("std");
const Allocator = std.mem.Allocator;
const Vm = @import("../Vm.zig");
const Frame = Vm.Frame;
const Value = @import("../value.zig").Value;
const String = @import("../string.zig").String;
const object = @import("../object.zig");
const Object = object.Object;
const bytecode = @import("../bytecode.zig");
const Code = bytecode.Code;
const Cache = bytecode.Cache;
const Instruction = bytecode.Instruction;
const Upvalue = bytecode.Upvalue;
const Realm = @import("../Realm.zig");
const Assembler = @import("Assembler.zig");
const Label = Assembler.Label;
const Mem = Assembler.Mem;
const at = Assembler.at;
const stubs = @import("stubs.zig");
const jit = @import("../jit.zig");

const Translator = @This();
const Error = Allocator.Error || error{Refused};

const registers = stubs.registers;
const machine = stubs.machine;
const object_bits = stubs.object_bits;
const int_bits = stubs.int_bits;
const empty = stubs.empty;
const vm_offset = stubs.vm;

vm: *Vm,
a: Assembler,
code: *Code,
cell: usize,
labels: []Label,
leaders: std.DynamicBitSetUnmanaged,
captured: std.DynamicBitSetUnmanaged,
single_def: std.DynamicBitSetUnmanaged,
in_entry_block: bool = true,
has_eval: bool = false,
facts: []Fact,
generation: u32 = 1,
held: ?u16 = null,
cold: std.ArrayList(Cold) = .empty,
index: u32 = 0,
sites: []jit.Site,
used_sites: usize = 0,
construct_sites: []jit.ConstructSite,
used_construct_sites: usize = 0,

const permanent_generation: u32 = std.math.maxInt(u32);

const Known = union(enum) {
    any,
    int,
    constant: i32,
    number,
    boolean,
    nullish,
    object,
    string,

    fn isInt(k: Known) bool {
        return k == .int or k == .constant;
    }

    fn isNumber(k: Known) bool {
        return k.isInt() or k == .number;
    }

    fn neverNumber(k: Known) bool {
        return k == .boolean or k == .nullish or k == .object or k == .string;
    }

    fn comparesByBits(k: Known) bool {
        return k == .boolean or k == .nullish or k == .object;
    }
};

const Fact = struct { generation: u32 = 0, known: Known = .any };

const Numeric = enum { add, sub, mul };
const Relation = enum { lt, le, gt, ge };

const Cold = struct {
    entry: Label,
    done: Label,
    index: u32,
    left: Known = .any,
    right: Known = .any,
    work: union(enum) {
        helper: stubs.HelperName,
        reload,
        numeric: Numeric,
        bitwise: bytecode.Op,
        relation: struct { relation: Relation, wanted: bool, target: ?Label },
        branch: Label,
        negate,
        truthy: struct { wanted: bool, target: ?Label },
        loose: struct { wanted: bool, target: ?Label },
        strict: struct { wanted: bool, target: ?Label },
        typed_get,
        any_property: Label,
        any_store: Label,
        find_property,
        string_property: Label,
        find_store,
        find_store_index,
        find_string,
        find_index,
        typed_set,
        finish_return,
        construct_return,
    },
};

const max_instructions = 60_000;

pub fn compile(vm: *Vm, code: *Code) Error!*jit.Native {
    if (code.instructions.len > max_instructions) return error.Refused;
    var arena: std.heap.ArenaAllocator = .init(vm.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    var calls: usize = 0;
    var constructs: usize = 0;
    for (code.instructions) |i| {
        calls += @intFromBool(i.op == .call);
        constructs += @intFromBool(i.op == .construct);
    }
    const sites = try vm.gpa.alloc(jit.Site, calls);
    errdefer vm.gpa.free(sites);
    @memset(sites, .{});
    const construct_sites = try vm.gpa.alloc(jit.ConstructSite, constructs);
    errdefer vm.gpa.free(construct_sites);
    @memset(construct_sites, .{});
    var t: Translator = .{
        .sites = sites,
        .construct_sites = construct_sites,
        .vm = vm,
        .a = .{ .gpa = gpa },
        .code = code,
        .cell = stubs.cellOffset(),
        .labels = try gpa.alloc(Label, code.instructions.len + 1),
        .leaders = try .initEmpty(gpa, code.instructions.len + 1),
        .captured = try .initEmpty(gpa, code.register_count + 1),
        .single_def = try .initEmpty(gpa, code.register_count + 1),
        .facts = try gpa.alloc(Fact, code.register_count + 1),
    };
    @memset(t.facts, .{});
    for (t.labels) |*l| l.* = try t.a.label();
    t.findCaptured();
    t.findLeaders();
    try t.findSingleDefs(gpa);
    return t.translate();
}

fn translate(t: *Translator) Error!*jit.Native {
    const a = &t.a;
    try a.trap();
    const can_prologue = !t.code.is_generator and !t.code.is_async and !t.code.is_derived;
    const entry_label = if (can_prologue) try t.prologue() else null;
    var i: u32 = 0;
    while (i < t.code.instructions.len) {
        a.bind(t.labels[i]);
        if (t.leaders.isSet(i)) {
            if (i > 0) t.in_entry_block = false;
            t.forget();
        }
        if (t.in_entry_block) {
            for (t.code.handlers) |h| if (i >= h.start and i < h.end) {
                t.in_entry_block = false;
                break;
            };
        }
        t.index = i;
        const op = t.code.instructions[i].op;
        const n = lengthAt(t.code, i);
        const held = t.held;
        try t.instruction(t.code.instructions[i]);
        if (t.held == held) t.held = null;
        if (t.in_entry_block and (targetAt(t.code, i) != null or suspends(op) or op == .ret or op == .throw or op == .rethrow)) {
            t.in_entry_block = false;
        }
        for (i + 1..i + n) |k| a.bind(t.labels[k]);
        i += n;
    }
    a.bind(t.labels[t.code.instructions.len]);
    try a.trap();
    var c: usize = 0;
    while (c < t.cold.items.len) : (c += 1) try t.emitCold(t.cold.items[c]);
    a.finish();
    return t.install(entry_label);
}

fn install(t: *Translator, entry_label: ?Label) Error!*jit.Native {
    const gpa = t.vm.gpa;
    const entries = try gpa.alloc(u32, t.code.instructions.len + 1);
    errdefer gpa.free(entries);
    for (entries, 0..) |*e, i| e.* = if (t.leaders.isSet(i)) t.a.offsetOf(t.labels[i]) else 0;
    const native = try gpa.create(jit.Native);
    errdefer gpa.destroy(native);
    const owner = t.vm.jit.memory.?;
    const block = owner.install(&t.a) orelse return error.OutOfMemory;
    const entry_addr = if (entry_label) |l| block.base + t.a.offsetOf(l) else 0;
    native.* = .{
        .owner = owner,
        .memory = block.memory,
        .base = block.base,
        .entries = entries,
        .sites = t.sites,
        .construct_sites = t.construct_sites,
        .call_entry = if (t.code.isPlain()) entry_addr else 0,
        .construct_entry = if (entry_addr != 0 and t.code.isConstructor()) entry_addr else 0,
    };
    return native;
}

fn lengthAt(code: *const Code, i: u32) u32 {
    const op = code.instructions[i];
    return switch (op.op) {
        .jump_lt, .jump_le, .jump_gt, .jump_ge, .jump_seq, .jump_eq, .iterator_next, .for_in_next, .class => 2,
        .copy_properties => if (op.x == 1) 2 else 1,
        else => 1,
    };
}

fn targetAt(code: *const Code, i: u32) ?u32 {
    const op = code.instructions[i];
    const from, const word = switch (op.op) {
        .jump, .jump_if_true, .jump_if_false, .jump_if_nullish, .jump_if_undefined, .jump_if_defined, .resume_yield, .resume_delegate, .yield_star_result => .{ i + 1, op },
        .jump_lt, .jump_le, .jump_gt, .jump_ge, .jump_seq, .jump_eq, .iterator_next, .for_in_next => .{ i + 2, code.instructions[i + 1] },
        else => return null,
    };
    return @intCast(@as(i64, from) + word.bc());
}

fn suspends(op: bytecode.Op) bool {
    return switch (op) {
        .initial_yield, .yield, .await, .yield_star, .generator_return => true,
        else => false,
    };
}

fn findLeaders(t: *Translator) void {
    t.leaders.set(0);
    var i: u32 = 0;
    while (i < t.code.instructions.len) {
        const n = lengthAt(t.code, i);
        if (targetAt(t.code, i)) |target| t.leaders.set(target);
        if (suspends(t.code.instructions[i].op)) t.leaders.set(i + n);
        i += n;
    }
    for (t.code.handlers) |h| t.leaders.set(h.target);
    t.leaders.unset(t.code.instructions.len);
}

fn findCaptured(t: *Translator) void {
    for (t.code.functions) |f| for (f.upvalues) |u| if (u.from_parent_register) t.captured.set(u.index);
    for (t.code.eval_envs) |env| for (env) |b| if (b.from_register) t.captured.set(b.index);
}

fn findSingleDefs(t: *Translator, gpa: Allocator) Allocator.Error!void {
    const n_regs = t.code.register_count + 1;
    const writes = try gpa.alloc(u8, n_regs);
    @memset(writes, 0);
    const mark = struct {
        fn w(arr: []u8, r: usize) void {
            if (r < arr.len and arr[r] < 2) arr[r] += 1;
        }
        fn multi(arr: []u8, r: usize) void {
            if (r < arr.len) arr[r] = 2;
        }
    };
    for (0..@min(t.code.parameter_count, n_regs)) |r| writes[r] = 2;
    for (t.code.handlers) |h| mark.multi(writes, h.register);
    var i: u32 = 0;
    while (i < t.code.instructions.len) {
        const inst = t.code.instructions[i];
        const step = lengthAt(t.code, i);
        switch (inst.op) {
            .data, .nop, .set_upvalue, .set_upvalue_checked, .init_upvalue, .check_initialized, .throw_constant, .set_global, .init_global, .declare_global, .set_property, .set_index, .set_super, .set_private, .define_private, .jump, .jump_if_true, .jump_if_false, .jump_if_nullish, .jump_if_undefined, .jump_if_defined, .jump_lt, .jump_le, .jump_gt, .jump_ge, .jump_seq, .jump_eq, .ret, .throw, .rethrow, .array_push, .array_hole, .array_spread, .define_field, .define_index, .define_method, .set_literal_prototype, .copy_properties, .set_home, .set_name, .set_fields, .init_fields, .resume_yield, .resume_delegate, .generator_return, .close_upvalues, .require_object, .leave, .enter_native => {},
            .direct_eval => {
                t.has_eval = true;
                t.in_entry_block = false;
                mark.multi(writes, inst.a);
            },
            .class => {
                mark.multi(writes, inst.a);
                mark.multi(writes, @as(usize, inst.a) + 1);
            },
            .get_iterator => {
                mark.multi(writes, inst.a);
                mark.multi(writes, @as(usize, inst.a) + 1);
                mark.multi(writes, @as(usize, inst.a) + 2);
            },
            .iterator_next, .iterator_step => {
                mark.multi(writes, inst.a);
                mark.multi(writes, @as(usize, inst.b) + 1);
                mark.multi(writes, @as(usize, inst.b) + 2);
            },
            .iterator_close => {
                mark.multi(writes, @as(usize, inst.a) + 2);
                mark.multi(writes, inst.b);
            },
            .iterator_result_value => {
                mark.multi(writes, inst.a);
                mark.multi(writes, inst.c);
            },
            .yield_star_result => {
                mark.multi(writes, @as(usize, inst.a) + 1);
            },
            .yield_star => {
                mark.multi(writes, inst.a);
                mark.multi(writes, inst.c);
                mark.multi(writes, @as(usize, inst.c) + 1);
            },
            else => mark.w(writes, inst.a),
        }
        i += step;
    }
    for (writes, 0..) |count, r| {
        if (count == 1 and !t.captured.isSet(r)) t.single_def.set(r);
    }
}

fn forget(t: *Translator) void {
    t.generation += 1;
    t.held = null;
}

fn know(t: *Translator, r: u16) Known {
    const f = t.facts[r];
    return if (f.generation == t.generation or f.generation == permanent_generation) f.known else .any;
}

fn learn(t: *Translator, r: u16, known: Known) void {
    const k = if (t.captured.isSet(r)) .any else known;
    const gen = if (t.in_entry_block and t.single_def.isSet(r) and k != .any) permanent_generation else t.generation;
    t.facts[r] = .{ .generation = gen, .known = k };
}

fn slot(r: usize) Mem {
    return at(registers, r * 8);
}

fn loadRegister(t: *Translator, d: Assembler.Reg, r: u16) Error!void {
    if (t.held == r) return t.a.move(.qword, d, .rax);
    try t.a.load(.qword, d, slot(r));
}

fn loadPair(t: *Translator, left: u16, right: u16) Error!void {
    if (t.held == right) {
        try t.a.move(.qword, .rcx, .rax);
        if (left != right) try t.a.load(.qword, .rax, slot(left));
        return;
    }
    try t.a.load(.qword, .rcx, slot(right));
    if (t.held != left) try t.a.load(.qword, .rax, slot(left));
}

fn result(t: *Translator, r: u16, known: Known) Error!void {
    try t.a.store(.qword, slot(r), .rax);
    t.learn(r, known);
    t.hold(r);
}

fn hold(t: *Translator, r: u16) void {
    t.held = r;
}

fn postpone(t: *Translator, c: Cold) Error!void {
    try t.cold.append(t.a.gpa, c);
}

fn slowly(t: *Translator, helper: stubs.HelperName) Error!Cold {
    const c: Cold = .{ .entry = try t.a.label(), .done = try t.a.label(), .index = t.index, .work = .{ .helper = helper } };
    try t.postpone(c);
    return c;
}

fn reloading(t: *Translator) Error!Cold {
    const c: Cold = .{ .entry = try t.a.label(), .done = try t.a.label(), .index = t.index, .work = .reload };
    try t.postpone(c);
    return c;
}

fn callHelper(t: *Translator, index: u32, name: stubs.HelperName) Error!void {
    try t.a.immediate(.rdx, index);
    try t.a.callOut(t.vm.jit.shared.helpers[@backingInt(name)]);
}

fn checkTag(t: *Translator, r: Assembler.Reg, scratch: Assembler.Reg, tag: i32, otherwise: Label) Error!void {
    try t.a.move(.qword, scratch, r);
    try t.a.shift(.qword, .shr, scratch, 48);
    try t.a.aluImmediate(.dword, .cmp, scratch, tag);
    try t.a.jumpIf(.not_equal, otherwise);
}

fn checkInt(t: *Translator, r: Assembler.Reg, known: Known, otherwise: Label) Error!void {
    if (!known.isInt()) try t.checkTag(r, .rdx, stubs.int_tag, otherwise);
}

fn toPointer(t: *Translator, r: Assembler.Reg, known: Known, otherwise: Label) Error!void {
    const a = &t.a;
    try a.alu(.qword, .xor, r, object_bits);
    if (known == .object) return;
    try a.move(.qword, .rdx, r);
    try a.shift(.qword, .shr, .rdx, 48);
    try a.jumpIf(.not_equal, otherwise);
}

fn tagInt(t: *Translator) Error!void {
    try t.a.alu(.qword, .or_, .rax, int_bits);
}

fn special(v: Value) Mem {
    return .{ .base = empty, .disp = @intCast(@as(i64, @bitCast(@backingInt(v) -% @backingInt(Value.empty)))) };
}

fn booleanFrom(t: *Translator, c: Assembler.Condition) Error!void {
    try t.a.set(c, .rax);
    try t.a.zeroExtendByte(.rax, .rax);
    try t.a.lea(.rax, .{ .base = empty, .index = .rax, .disp = special(.false).disp });
}

fn frameField(t: *Translator, d: Assembler.Reg, comptime name: []const u8) Error!void {
    try t.a.load(.qword, d, at(.rsp, 0));
    try t.a.load(.qword, d, at(d, @offsetOf(Frame, name)));
}

fn cachePointer(t: *Translator, index: u32) Error!void {
    try t.a.immediate(.rcx, @intFromPtr(&t.code.caches[index]));
}

fn prologue(t: *Translator) Error!Label {
    const a = &t.a;
    const start = try a.bound();
    const few = try a.label();
    const filled = try a.label();
    const parameters = t.code.parameter_count;
    const count = t.code.register_count;
    try a.lea(.rax, special(.undefined));
    if (parameters > 0) {
        try a.aluImmediate(.qword, .cmp, .rdi, parameters);
        try a.jumpIf(.below, few);
        if (parameters <= 8) {
            for (0..parameters) |i| {
                try a.load(.qword, .rdx, at(.rsi, i * 8));
                try a.store(.qword, slot(i), .rdx);
            }
        } else try t.copyArguments(parameters);
    }
    try t.fill(parameters, count);
    try a.jump(filled);
    a.bind(few);
    if (parameters > 0) {
        try t.fill(0, count);
        const more = try a.label();
        const none = try a.label();
        try a.testRegister(.qword, .rdi, .rdi);
        try a.jumpIf(.equal, none);
        a.bind(more);
        try a.load(.qword, .rdx, .{ .base = .rsi, .index = .rdi, .scale = 3, .disp = -8 });
        try a.store(.qword, .{ .base = registers, .index = .rdi, .scale = 3, .disp = -8 }, .rdx);
        try a.aluImmediate(.qword, .sub, .rdi, 1);
        try a.jumpIf(.not_equal, more);
        a.bind(none);
    }
    a.bind(filled);
    return start;
}

fn copyArguments(t: *Translator, count: u32) Error!void {
    const a = &t.a;
    try a.immediate(.rcx, count);
    const more = try a.bound();
    try a.load(.qword, .rdx, .{ .base = .rsi, .index = .rcx, .scale = 3, .disp = -8 });
    try a.store(.qword, .{ .base = registers, .index = .rcx, .scale = 3, .disp = -8 }, .rdx);
    try a.aluImmediate(.qword, .sub, .rcx, 1);
    try a.jumpIf(.not_equal, more);
}

fn fill(t: *Translator, from: u32, to: u32) Error!void {
    if (from >= to) return;
    const a = &t.a;
    const n = to - from;
    if (n == 1) return a.store(.qword, slot(from), .rax);
    try a.toXmm(.xmm0, .rax);
    try a.duplicate(.xmm0);
    if (n <= 32) {
        var i: u32 = 0;
        while (i + 2 <= n) : (i += 2) try a.storeVector(slot(from + i), .xmm0);
        if (n % 2 == 1) try a.store(.qword, slot(to - 1), .rax);
        return;
    }
    if (n % 2 == 1) try a.store(.qword, slot(to - 1), .rax);
    try a.lea(.rcx, slot(from));
    try a.lea(.rdx, slot(to - n % 2));
    const more = try a.bound();
    try a.storeVector(at(.rcx, 0), .xmm0);
    try a.aluImmediate(.qword, .add, .rcx, 16);
    try a.alu(.qword, .cmp, .rcx, .rdx);
    try a.jumpIf(.below, more);
}

fn instruction(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    switch (i.op) {
        .data, .nop => {},
        .leave, .enter_native, .get_upvalue_checked, .set_upvalue_checked, .init_upvalue => return error.Refused,
        .load_constant => try t.loadConstant(i),
        .load_int => try t.loadInt(i),
        .load_value => {
            try a.lea(.rax, special(@fromBackingInt(@intCast(@backingInt(Value.undefined) + i.x))));
            try t.result(i.a, switch (i.x) {
                0, 1 => .nullish,
                2, 3 => .boolean,
                else => .any,
            });
        },
        .move => {
            try t.loadRegister(.rax, i.b);
            try t.result(i.a, t.know(i.b));
        },
        .get_upvalue => {
            try t.upvalue(.rcx, i.b);
            try a.load(.qword, .rax, at(.rcx, 0));
            try t.result(i.a, .any);
        },
        .set_upvalue => {
            try t.loadRegister(.rax, i.b);
            try t.upvalue(.rcx, i.a);
            try a.store(.qword, at(.rcx, 0), .rax);
        },
        .check_initialized => {
            if (i.x != 1 and t.know(i.a) != .any) return;
            const c = try t.slowly(.step);
            try t.loadRegister(.rax, i.a);
            try a.alu(.qword, .cmp, .rax, empty);
            try a.jumpIf(if (i.x == 1) .not_equal else .equal, c.entry);
            a.bind(c.done);
            if (i.x != 1) t.hold(i.a);
        },
        .get_global => try t.getGlobal(i),
        .set_global => try t.setGlobal(i),
        .get_property => try t.getProperty(i),
        .set_property => try t.setProperty(i),
        .define_field => try t.defineField(i),
        .get_index => try t.getIndex(i),
        .set_index => try t.setIndex(i),
        .add, .sub, .mul => try t.arithmetic(i),
        .div => try t.divide(i),
        .mod => try t.remainder(i),
        .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => try t.bitwise(i),
        .seq, .sne => try t.strictEquality(i.b, i.c, i.op == .seq, null, i.a),
        .jump_seq => try t.strictEquality(i.a, i.b, i.x != 0, t.destination(), 0),
        .eq, .ne => try t.looseEquality(i.b, i.c, i.op == .eq, null, i.a),
        .jump_eq => try t.looseEquality(i.a, i.b, i.x != 0, t.destination(), 0),
        .lt, .le, .gt, .ge => try t.relational(relationOf(i.op), i.b, i.c, true, null, i.a),
        .jump_lt, .jump_le, .jump_gt, .jump_ge => try t.relational(relationOf(i.op), i.a, i.b, i.x != 0, t.destination(), 0),
        .negate => try t.negate(i),
        .bit_not => {
            const known = t.know(i.b);
            const c = try t.reloading();
            try t.loadRegister(.rax, i.b);
            try t.checkInt(.rax, known, c.entry);
            try a.invert(.rax);
            try t.tagInt();
            a.bind(c.done);
            try t.result(i.a, if (known.isNumber()) .int else .any);
        },
        .in => {
            try t.callHelper(t.index, .inOp);
            try t.result(i.a, .boolean);
        },
        .instanceof => {
            try t.callHelper(t.index, .instanceOf);
            try t.result(i.a, .boolean);
        },
        .copy_properties => try t.callHelper(t.index, .copyProperties),
        .create_rest => {
            try t.callHelper(t.index, .createRest);
            try t.result(i.a, .object);
        },
        .create_arguments => {
            try t.callHelper(t.index, .createArguments);
            try t.result(i.a, .object);
        },
        .array_spread => try t.callHelper(t.index, .arraySpread),
        .not => try t.truthiness(i.b, false, null, i.a),
        .jump_if_true => try t.truthiness(i.a, true, t.destination(), 0),
        .jump_if_false => try t.truthiness(i.a, false, t.destination(), 0),
        .jump_if_nullish => {
            try t.loadRegister(.rax, i.a);
            try t.compareNullish();
            try a.jumpIf(.below_equal, t.destination().?);
            t.hold(i.a);
        },
        .jump_if_undefined, .jump_if_defined => {
            try t.loadRegister(.rax, i.a);
            try a.lea(.rcx, special(.undefined));
            try a.alu(.qword, .cmp, .rax, .rcx);
            try a.jumpIf(if (i.op == .jump_if_undefined) .equal else .not_equal, t.destination().?);
            t.hold(i.a);
        },
        .typeof => {
            try t.loadRegister(.rax, i.b);
            try a.immediate(.r9, t.index);
            try a.callOut(t.vm.jit.shared.type_of);
            try t.result(i.a, .string);
        },
        .to_number, .to_numeric => {
            const known = t.know(i.b);
            try t.loadRegister(.rax, i.b);
            if (known.isNumber()) return t.result(i.a, known);
            const c = try t.reloading();
            try a.move(.qword, .rdx, .rax);
            try a.shift(.qword, .shr, .rdx, 48);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.int_tag);
            try a.jumpIf(.above, c.entry);
            a.bind(c.done);
            try t.result(i.a, if (i.op == .to_number) .number else .any);
        },
        .increment, .decrement => try t.increment(i),
        .jump => try t.jump(i),
        .call => try t.call(i, t.vm.jit.shared.call),
        .construct, .construct_spread => try t.call(i, t.vm.jit.shared.construct),
        .ret => try t.ret(i),
        .new_object => {
            try a.immediate(.rdx, t.index);
            try a.callOut(t.vm.jit.shared.new_object);
            try t.result(i.a, .object);
        },
        .new_array => {
            if (i.index() == 0) {
                try a.immediate(.rdx, t.index);
                try a.callOut(t.vm.jit.shared.new_array);
            } else try t.callHelper(t.index, .newArray);
            try t.result(i.a, .object);
        },
        .array_push => try t.arrayPush(i),
        .closure => {
            const sub = t.code.functions[i.index()];
            if (sub.upvalues.len == 0 and !sub.is_generator and !sub.is_async) {
                const has_prototype = sub.kind == .normal;
                try a.immediate(.rdi, @intFromPtr(sub));
                try a.immediate(.rsi, @intFromBool(has_prototype));
                try a.immediate(.r9, t.index);
                try a.callOut(t.vm.jit.shared.closure);
            } else try t.callHelper(t.index, .closure);
            try t.result(i.a, .object);
        },
        .load_this => try t.loadThis(i),
        .load_callee => {
            try t.frameField(.rax, "callee");
            try a.alu(.qword, .or_, .rax, object_bits);
            try t.result(i.a, .object);
        },
        .load_new_target => {
            try t.frameField(.rax, "new_target");
            try t.result(i.a, .any);
        },
        .iterator_next => try t.iteratorNext(i),
        .close_upvalues => {
            const c = try t.slowly(.step);
            try t.frameField(.rax, "upvalues");
            try a.testRegister(.qword, .rax, .rax);
            try a.jumpIf(.not_equal, c.entry);
            a.bind(c.done);
        },
        .for_in_start => {
            try t.callHelper(t.index, .forInStart);
            try t.result(i.a, .any);
        },
        .for_in_next => {
            try t.loadRegister(.rax, i.b);
            try a.immediate(.r9, t.index);
            try a.callOut(t.vm.jit.shared.for_in_next);
            try a.alu(.qword, .cmp, .rax, empty);
            try a.jumpIf(.equal, t.destination().?);
            try t.result(i.a, .string);
        },
        .require_object => {
            const c = try t.slowly(.step);
            try t.loadRegister(.rax, i.a);
            try t.compareNullish();
            try a.jumpIf(.below_equal, c.entry);
            a.bind(c.done);
        },
        .initial_yield, .yield, .await, .yield_star, .generator_return => try t.bail(t.index),
        else => try t.generic(),
    }
}

fn destination(t: *Translator) ?Label {
    return t.labels[targetAt(t.code, t.index).?];
}

fn bail(t: *Translator, index: u32) Error!void {
    try t.a.immediate(.rdx, index);
    try t.a.jumpOut(t.vm.jit.shared.bail);
}

fn generic(t: *Translator) Error!void {
    try t.callHelper(t.index, .step);
    t.forget();
    if (targetAt(t.code, t.index)) |to| {
        try t.a.aluImmediate(.dword, .cmp, .rax, @intCast(t.index + lengthAt(t.code, t.index)));
        try t.a.jumpIf(.not_equal, t.labels[to]);
    }
}

const largest_immediate = 0xFFFF;

fn embeddable(x: i32) bool {
    return x >= -largest_immediate and x <= largest_immediate;
}

fn loadConstant(t: *Translator, i: Instruction) Error!void {
    const v = &t.code.constants[i.index()];
    try t.a.immediate(.rax, @intFromPtr(v));
    try t.a.load(.qword, .rax, at(.rax, 0));
    try t.result(i.a, if (v.isNumber()) .number else if (v.isString()) .string else .any);
}

fn loadInt(t: *Translator, i: Instruction) Error!void {
    const x = i.bc();
    if (embeddable(x)) try t.a.immediate(.rax, @as(u32, @bitCast(x))) else {
        try t.a.immediate(.rcx, @intFromPtr(&t.code.instructions[t.index]) + 4);
        try t.a.load(.dword, .rax, at(.rcx, 0));
    }
    try t.tagInt();
    try t.result(i.a, .{ .constant = x });
}

fn upvalue(t: *Translator, d: Assembler.Reg, index: u16) Error!void {
    try t.frameField(d, "upvalue_table");
    try t.a.load(.qword, d, at(d, @as(usize, index) * 8));
    try t.a.load(.qword, d, at(d, @offsetOf(Upvalue, "location")));
}

fn slotAddress(t: *Translator, base: Assembler.Reg) Error!void {
    const a = &t.a;
    const far = try a.label();
    const done = try a.label();
    try a.load(.dword, .rdx, at(.rcx, @offsetOf(Cache, "slot")));
    try a.aluImmediate(.dword, .cmp, .rdx, Object.inline_count);
    try a.jumpIf(.above_equal, far);
    try a.lea(base, at(base, @offsetOf(Object, "inline_slots")));
    try a.jump(done);
    a.bind(far);
    try a.load(.qword, base, at(base, @offsetOf(Object, "slots")));
    try a.aluImmediate(.qword, .sub, base, Object.inline_count * 8);
    a.bind(done);
}

const indexed: Mem = .{ .base = .rsi, .index = .rdx, .scale = 3 };

fn globalSlot(t: *Translator, i: Instruction, otherwise: Label) Error!void {
    const a = &t.a;
    try t.cachePointer(i.index());
    try a.load(.qword, .rsi, at(.rcx, @offsetOf(Cache, "holder")));
    try a.testRegister(.qword, .rsi, .rsi);
    try a.jumpIf(.equal, otherwise);
    try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "shape")));
    try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "shape")));
    try a.jumpIf(.not_equal, otherwise);
    try a.load(.qword, .rdx, at(machine, vm_offset.realm));
    try a.load(.dword, .rdx, at(.rdx, @offsetOf(Realm, "global_epoch")));
    try a.aluMemory(.dword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "epoch")));
    try a.jumpIf(.not_equal, otherwise);
    try t.slotAddress(.rsi);
}

fn getGlobal(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c = try t.reloading();
    try t.globalSlot(i, c.entry);
    try a.load(.qword, .rax, indexed);
    try a.alu(.qword, .cmp, .rax, empty);
    try a.jumpIf(.equal, c.entry);
    a.bind(c.done);
    try t.result(i.a, .any);
}

fn setGlobal(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c = try t.slowly(.step);
    try t.loadRegister(.rax, i.a);
    try t.globalSlot(i, c.entry);
    try a.aluMemory(.qword, .cmp, empty, indexed);
    try a.jumpIf(.equal, c.entry);
    try a.store(.qword, indexed, .rax);
    a.bind(c.done);
}

fn getProperty(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const known = t.know(i.b);
    const cache = &t.code.caches[i.cacheIndex()];
    const is_length = cache.key == t.vm.name(.length);
    const c = try t.slowly(.getProperty);
    try t.loadRegister(.rax, i.b);
    if (is_length) try t.stringLength(c, known);
    const string_prototype = t.vm.realm.get(.string_prototype);
    const seen_on_string = !is_length and known != .object and cache.key != t.vm.name(.prototype) and cache.shape == string_prototype.shape and cache.holder != null and !string_prototype.shape.dictionary;
    if (seen_on_string and cache.settle()) {
        const not_string = try a.label();
        const other: Cold = .{ .entry = try a.label(), .done = c.done, .index = t.index, .work = .find_string };
        try t.postpone(other);
        if (known != .string) try t.checkTag(.rax, .rdx, stubs.string_tag, not_string);
        try t.cachePointer(i.cacheIndex());
        // An object may have been here since, and then the cache is about its prototype.
        try a.load(.qword, .rdx, at(machine, vm_offset.realm));
        try a.load(.qword, .rdx, at(.rdx, @offsetOf(Realm, "intrinsics") + @backingInt(Realm.Intrinsic.string_prototype) * 8));
        try a.load(.qword, .rdx, at(.rdx, @offsetOf(Object, "shape")));
        try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "quick_shape")));
        try a.jumpIf(.not_equal, other.entry);
        try a.load(.dword, .rdx, at(machine, vm_offset.prototype_epoch));
        try a.aluMemory(.dword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "quick_epoch")));
        try a.jumpIf(.not_equal, other.entry);
        try a.load(.qword, .rax, at(.rcx, @offsetOf(Cache, "quick_place")));
        try a.load(.qword, .rax, at(.rax, 0));
        if (known != .string) {
            try a.jump(c.done);
            a.bind(not_string);
            try t.toPointer(.rax, known, c.entry);
            try t.cachePointer(i.cacheIndex());
            try t.anyProperty(c.entry, c.done);
        }
        a.bind(c.done);
        return t.result(i.a, .any);
    }
    const non_object = if (!is_length and known != .object) blk: {
        const sp: Cold = .{ .entry = try a.label(), .done = c.done, .index = t.index, .work = .{ .string_property = c.entry } };
        try t.postpone(sp);
        break :blk sp.entry;
    } else c.entry;
    try t.toPointer(.rax, known, non_object);
    if (is_length) try t.arrayLength(c);
    try t.cachePointer(i.cacheIndex());
    if (!is_length and cache.key != t.vm.name(.prototype) and cache.settle()) {
        const other: Cold = .{ .entry = try a.label(), .done = c.done, .index = t.index, .work = .{ .any_property = c.entry } };
        try t.postpone(other);
        try a.load(.qword, .rdx, at(.rax, @offsetOf(Object, "shape")));
        try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "quick_shape")));
        try a.jumpIf(.not_equal, other.entry);
        if (cache.quick_slot == Cache.inherited) {
            try a.load(.dword, .rdx, at(machine, vm_offset.prototype_epoch));
            try a.aluMemory(.dword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "quick_epoch")));
            try a.jumpIf(.not_equal, other.entry);
            try a.load(.qword, .rax, at(.rcx, @offsetOf(Cache, "quick_place")));
            try a.load(.qword, .rax, at(.rax, 0));
        } else try a.load(.qword, .rax, try t.quickSlot(.rax, cache.quick_slot));
    } else try t.anyProperty(c.entry, c.done);
    a.bind(c.done);
    try t.result(i.a, .any);
}

fn quickSlot(t: *Translator, base: Assembler.Reg, index: u32) Error!Mem {
    if (index < Object.inline_count) return at(base, @offsetOf(Object, "inline_slots") + @as(usize, index) * 8);
    try t.a.load(.qword, base, at(base, @offsetOf(Object, "slots")));
    return at(base, @as(usize, index - Object.inline_count) * 8);
}

/// Reads the property that the cache at rcx is for from the object at rax.
fn anyProperty(t: *Translator, slow: Label, done: Label) Error!void {
    const a = &t.a;
    const other: Cold = .{ .entry = try a.label(), .done = done, .index = t.index, .work = .find_property };
    try t.postpone(other);
    try a.load(.qword, .rdx, at(.rax, @offsetOf(Object, "shape")));
    try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "shape")));
    try a.jumpIf(.not_equal, other.entry);
    try a.load(.qword, .rsi, at(.rcx, @offsetOf(Cache, "holder")));
    const own = try a.label();
    try a.testRegister(.qword, .rsi, .rsi);
    try a.jumpIf(.equal, own);
    try a.load(.dword, .rdx, at(.rcx, @offsetOf(Cache, "epoch")));
    try a.aluMemory(.dword, .cmp, .rdx, at(machine, vm_offset.prototype_epoch));
    try a.jumpIf(.not_equal, slow);
    try t.slotAddress(.rsi);
    try a.load(.qword, .rax, indexed);
    try a.jump(done);
    a.bind(own);
    try a.move(.qword, .rsi, .rax);
    try t.slotAddress(.rsi);
    try a.load(.qword, .rax, indexed);
    try a.alu(.qword, .cmp, .rax, empty);
    try a.jumpIf(.equal, slow);
}

fn stringLength(t: *Translator, c: Cold, known: Known) Error!void {
    if (known == .object) return;
    const a = &t.a;
    const other = try a.label();
    try t.checkTag(.rax, .rdx, stubs.string_tag, other);
    try a.shift(.qword, .shl, .rax, 16);
    try a.shift(.qword, .shr, .rax, 16);
    try a.load(.dword, .rax, at(.rax, @offsetOf(String, "len")));
    try t.tagInt();
    try a.jump(c.done);
    a.bind(other);
}

fn arrayLength(t: *Translator, c: Cold) Error!void {
    const a = &t.a;
    const other = try a.label();
    try a.compareByte(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.array));
    try a.jumpIf(.not_equal, other);
    try a.load(.dword, .rax, at(.rax, @offsetOf(Object, "length")));
    try a.testRegister(.dword, .rax, .rax);
    try a.jumpIf(.sign, c.entry);
    try t.tagInt();
    try a.jump(c.done);
    a.bind(other);
}

fn setProperty(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c = try t.slowly(.setProperty);
    const cache = &t.code.caches[i.cacheIndex()];
    try t.loadPair(i.b, i.a);
    try a.move(.qword, .rsi, .rcx);
    try t.toPointer(.rsi, t.know(i.a), c.entry);
    try t.cachePointer(i.cacheIndex());
    if (cache.holder == null and cache.settle()) {
        const other: Cold = .{ .entry = try a.label(), .done = c.done, .index = t.index, .work = .{ .any_store = c.entry } };
        try t.postpone(other);
        try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "shape")));
        try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "quick_shape")));
        try a.jumpIf(.not_equal, other.entry);
        try a.store(.qword, try t.quickSlot(.rsi, cache.quick_slot), .rax);
    } else try t.anyStore(c.entry, c.done);
    a.bind(c.done);
    if (t.know(i.a) == .any) t.learn(i.a, .any);
}

/// Stores rax in the property that the cache at rcx is for, on the object at rsi.
fn anyStore(t: *Translator, slow: Label, done: Label) Error!void {
    const a = &t.a;
    const other: Cold = .{ .entry = try a.label(), .done = done, .index = t.index, .work = .find_store };
    try t.postpone(other);
    try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "shape")));
    try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "shape")));
    try a.jumpIf(.not_equal, other.entry);
    const existing = try a.label();
    try a.load(.qword, .rdi, at(.rcx, @offsetOf(Cache, "next_shape")));
    try a.testRegister(.qword, .rdi, .rdi);
    try a.jumpIf(.equal, existing);
    try a.load(.dword, .rdx, at(.rcx, @offsetOf(Cache, "epoch")));
    try a.aluMemory(.dword, .cmp, .rdx, at(machine, vm_offset.prototype_epoch));
    try a.jumpIf(.not_equal, slow);
    try a.compareByte(at(.rsi, @offsetOf(Object, "extensible")), 0);
    try a.jumpIf(.equal, slow);
    try a.compareByte(at(.rsi, @offsetOf(Object, "is_prototype")), 0);
    try a.jumpIf(.not_equal, slow);
    try t.growInline(slow);
    a.bind(existing);
    try t.slotAddress(.rsi);
    try a.store(.qword, indexed, .rax);
}

fn growInline(t: *Translator, slow: Label) Error!void {
    const a = &t.a;
    const fits = try a.label();
    try a.load(.dword, .rdx, at(.rcx, @offsetOf(Cache, "slot")));
    try a.aluImmediate(.dword, .sub, .rdx, Object.inline_count);
    try a.jumpIf(.below, fits);
    try a.aluMemory(.dword, .cmp, .rdx, at(.rsi, @offsetOf(Object, "slot_capacity")));
    try a.jumpIf(.above_equal, slow);
    a.bind(fits);
    try a.store(.qword, at(.rsi, @offsetOf(Object, "shape")), .rdi);
}

fn defineField(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c = try t.slowly(.defineField);
    try t.loadPair(i.b, i.a);
    try a.move(.qword, .rsi, .rcx);
    try t.toPointer(.rsi, .object, c.entry);
    try t.cachePointer(i.cacheIndex());
    try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "shape")));
    try a.aluMemory(.qword, .cmp, .rdx, at(.rcx, @offsetOf(Cache, "shape")));
    try a.jumpIf(.not_equal, c.entry);
    try a.load(.qword, .rdi, at(.rcx, @offsetOf(Cache, "next_shape")));
    try t.growInline(c.entry);
    try t.slotAddress(.rsi);
    try a.store(.qword, indexed, .rax);
    a.bind(c.done);
}

fn getIndex(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .typed_get };
    const slow: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .find_index };
    try t.postpone(slow);
    try t.loadPair(i.b, i.c);
    try t.toPointer(.rax, t.know(i.b), slow.entry);
    try t.checkInt(.rcx, t.know(i.c), slow.entry);
    try a.move(.dword, .rcx, .rcx);
    try a.aluMemory(.dword, .cmp, .rcx, at(.rax, @offsetOf(Object, "element_count")));
    try a.jumpIf(.above_equal, c.entry);
    try a.compareByte(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.proxy));
    try a.jumpIf(.equal, slow.entry);
    try a.load(.qword, .rdx, at(.rax, @offsetOf(Object, "elements")));
    try a.load(.qword, .rdx, .{ .base = .rdx, .index = .rcx, .scale = 3 });
    try a.alu(.qword, .cmp, .rdx, empty);
    try a.jumpIf(.equal, slow.entry);
    try a.move(.qword, .rax, .rdx);
    a.bind(slow.done);
    a.bind(c.done);
    try t.postpone(c);
    try t.result(i.a, .any);
}

fn setIndex(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const typed: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .typed_set };
    const find_key: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .find_store_index };
    const slow = try t.slowly(.setIndex);
    try t.postpone(find_key);
    try t.loadPair(i.a, i.b);
    try t.toPointer(.rax, t.know(i.a), slow.entry);
    try t.checkInt(.rcx, t.know(i.b), find_key.entry);
    try a.move(.dword, .rcx, .rcx);
    try a.load(.qword, .rdx, slot(i.c));
    try a.loadExtended(.zero_byte, .rsi, at(.rax, @offsetOf(Object, "class")));
    comptime std.debug.assert(@backingInt(object.Class.object) == 0 and @backingInt(object.Class.array) == 1);
    try a.aluImmediate(.dword, .cmp, .rsi, 1);
    try a.jumpIf(.above, typed.entry);
    try a.aluMemory(.dword, .cmp, .rcx, at(.rax, @offsetOf(Object, "element_count")));
    const append_check = try a.label();
    try a.jumpIf(.above_equal, append_check);
    try a.load(.qword, .rsi, at(.rax, @offsetOf(Object, "elements")));
    try a.lea(.rsi, .{ .base = .rsi, .index = .rcx, .scale = 3 });
    try a.aluMemory(.qword, .cmp, empty, at(.rsi, 0));
    try a.jumpIf(.equal, slow.entry);
    try a.store(.qword, at(.rsi, 0), .rdx);
    try a.jump(slow.done);
    a.bind(append_check);
    try a.jumpIf(.above, slow.entry);
    try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(object.Class.array));
    try a.jumpIf(.not_equal, slow.entry);
    try a.aluMemory(.dword, .cmp, .rcx, at(.rax, @offsetOf(Object, "length")));
    try a.jumpIf(.not_equal, slow.entry);
    try a.aluMemory(.dword, .cmp, .rcx, at(.rax, @offsetOf(Object, "element_capacity")));
    try a.jumpIf(.above_equal, slow.entry);
    try a.compareByte(at(.rax, @offsetOf(Object, "extensible")), 0);
    try a.jumpIf(.equal, slow.entry);
    try a.compareByte(at(.rax, @offsetOf(Object, "length_writable")), 0);
    try a.jumpIf(.equal, slow.entry);
    try a.load(.qword, .rdi, at(machine, vm_offset.realm));
    try a.load(.dword, .rsi, at(.rdi, @offsetOf(Realm, "iteration_epoch")));
    try a.aluMemory(.dword, .cmp, .rsi, at(machine, vm_offset.prototype_epoch));
    try a.jumpIf(.not_equal, slow.entry);
    try a.load(.qword, .rsi, at(.rax, @offsetOf(Object, "shape")));
    try a.load(.qword, .rsi, at(.rsi, @offsetOf(object.Shape, "prototype")));
    try a.aluMemory(.qword, .cmp, .rsi, at(.rdi, @offsetOf(Realm, "intrinsics") + @backingInt(Realm.Intrinsic.array_prototype) * 8));
    try a.jumpIf(.not_equal, slow.entry);
    try a.load(.qword, .rsi, at(.rax, @offsetOf(Object, "elements")));
    try a.store(.qword, .{ .base = .rsi, .index = .rcx, .scale = 3 }, .rdx);
    try a.aluImmediate(.dword, .add, .rcx, 1);
    try a.store(.dword, at(.rax, @offsetOf(Object, "element_count")), .rcx);
    try a.store(.dword, at(.rax, @offsetOf(Object, "length")), .rcx);
    a.bind(find_key.done);
    a.bind(slow.done);
    a.bind(typed.done);
    try t.postpone(typed);
}

fn arrayPush(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c = try t.slowly(.arrayPush);
    try t.loadPair(i.a, i.b);
    try a.alu(.qword, .xor, .rax, object_bits);
    try a.load(.dword, .rdx, at(.rax, @offsetOf(Object, "element_count")));
    try a.aluMemory(.dword, .cmp, .rdx, at(.rax, @offsetOf(Object, "element_capacity")));
    try a.jumpIf(.above_equal, c.entry);
    try a.load(.qword, .rsi, at(.rax, @offsetOf(Object, "elements")));
    try a.store(.qword, .{ .base = .rsi, .index = .rdx, .scale = 3 }, .rcx);
    try a.aluImmediate(.dword, .add, .rdx, 1);
    try a.store(.dword, at(.rax, @offsetOf(Object, "element_count")), .rdx);
    try a.store(.dword, at(.rax, @offsetOf(Object, "length")), .rdx);
    a.bind(c.done);
}

fn arithmetic(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const left = t.know(i.b);
    const right = t.know(i.c);
    const op: Numeric = switch (i.op) {
        .add => .add,
        .sub => .sub,
        else => .mul,
    };
    if (op == .add and (left.neverNumber() or right.neverNumber())) {
        try t.callHelper(t.index, .add);
        return t.result(i.a, if (left == .string or right == .string) .string else .any);
    }
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .left = left, .right = right, .work = .{ .numeric = op } };
    try t.postpone(c);
    if (right == .constant and embeddable(right.constant) and op != .mul) {
        try t.loadRegister(.rax, i.b);
        try t.checkInt(.rax, left, c.entry);
        try a.move(.dword, .rcx, .rax);
        try a.aluImmediate(.dword, if (op == .add) .add else .sub, .rcx, right.constant);
        try a.jumpIf(.overflow, c.entry);
        try a.move(.dword, .rax, .rcx);
    } else {
        try t.loadPair(i.b, i.c);
        try t.checkInt(.rax, left, c.entry);
        try t.checkInt(.rcx, right, c.entry);
        try a.move(.dword, .rdx, .rax);
        switch (op) {
            .add => try a.alu(.dword, .add, .rdx, .rcx),
            .sub => try a.alu(.dword, .sub, .rdx, .rcx),
            else => try a.multiply(.dword, .rdx, .rcx),
        }
        try a.jumpIf(.overflow, c.entry);
        if (op == .mul) {
            try a.testRegister(.dword, .rdx, .rdx);
            try a.jumpIf(.equal, c.entry);
        }
        try a.move(.dword, .rax, .rdx);
    }
    try t.tagInt();
    a.bind(c.done);
    try t.result(i.a, if (left.isNumber() and right.isNumber()) .number else .any);
}

fn divide(t: *Translator, i: Instruction) Error!void {
    const slow = try t.reloading();
    const left = t.know(i.b);
    const right = t.know(i.c);
    try t.loadPair(i.b, i.c);
    try t.toDouble(.xmm0, .rax, left, slow.entry);
    try t.toDouble(.xmm1, .rcx, right, slow.entry);
    try t.a.sse(.div, .xmm0, .xmm1);
    try stubs.boxNumber(&t.a);
    t.a.bind(slow.done);
    try t.result(i.a, if (left.isNumber() and right.isNumber()) .number else .any);
}

fn toDouble(t: *Translator, d: Assembler.Xmm, r: Assembler.Reg, known: Known, otherwise: Label) Error!void {
    const a = &t.a;
    if (known.isInt()) return a.intToDouble(.dword, d, r);
    const is_double = try a.label();
    const done = try a.label();
    try a.move(.qword, .rdx, r);
    try a.shift(.qword, .shr, .rdx, 48);
    try a.aluImmediate(.dword, .cmp, .rdx, stubs.int_tag);
    try a.jumpIf(.below, is_double);
    if (known != .number) try a.jumpIf(.above, otherwise);
    try a.intToDouble(.dword, d, r);
    try a.jump(done);
    a.bind(is_double);
    try a.toXmm(d, r);
    a.bind(done);
}

fn toInt32(t: *Translator, r: Assembler.Reg, known: Known, otherwise: Label) Error!void {
    if (known.isInt()) return;
    const a = &t.a;
    const done = try a.label();
    try a.move(.qword, .rdx, r);
    try a.shift(.qword, .shr, .rdx, 48);
    try a.aluImmediate(.dword, .cmp, .rdx, stubs.int_tag);
    try a.jumpIf(.equal, done);
    try a.jumpIf(.above, otherwise);
    try a.toXmm(.xmm0, r);
    try stubs.truncate(a, r, .xmm0, otherwise);
    a.bind(done);
}

fn remainder(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const left = t.know(i.b);
    const right = t.know(i.c);
    const c = try t.slowly(.remainder);
    try t.loadPair(i.b, i.c);
    try t.checkInt(.rax, left, c.entry);
    try t.checkInt(.rcx, right, c.entry);
    try a.testRegister(.dword, .rax, .rax);
    try a.jumpIf(.sign, c.entry);
    try a.testRegister(.dword, .rcx, .rcx);
    try a.jumpIf(.less_equal, c.entry);
    if (right == .constant and right.constant > 0 and std.math.isPowerOfTwo(right.constant) and embeddable(right.constant)) {
        try a.aluImmediate(.dword, .and_, .rax, right.constant - 1);
    } else {
        try a.move(.dword, .rax, .rax);
        try a.alu(.dword, .xor, .rdx, .rdx);
        try a.divideUnsigned(.rcx);
        try a.move(.dword, .rax, .rdx);
    }
    try t.tagInt();
    a.bind(c.done);
    try t.result(i.a, if (left.isNumber() and right.isNumber()) .number else .any);
}

fn bitwise(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const left = t.know(i.b);
    const right = t.know(i.c);
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .left = left, .right = right, .work = .{ .bitwise = i.op } };
    try t.postpone(c);
    if (right == .constant and embeddable(right.constant)) {
        try t.loadRegister(.rax, i.b);
        try t.checkInt(.rax, left, c.entry);
        const count: u8 = @intCast(right.constant & 31);
        switch (i.op) {
            .bit_and => try a.aluImmediate(.dword, .and_, .rax, right.constant),
            .bit_or => try a.aluImmediate(.dword, .or_, .rax, right.constant),
            .bit_xor => try a.aluImmediate(.dword, .xor, .rax, right.constant),
            .shl => try a.shift(.dword, .shl, .rax, count),
            .shr => try a.shift(.dword, .sar, .rax, count),
            else => {
                try a.shift(.dword, .shr, .rax, count);
                try a.testRegister(.dword, .rax, .rax);
                try a.jumpIf(.sign, c.entry);
            },
        }
    } else {
        try t.loadPair(i.b, i.c);
        try t.checkInt(.rax, left, c.entry);
        try t.checkInt(.rcx, right, c.entry);
        try t.combine(i.op, c.entry);
    }
    try t.tagInt();
    a.bind(c.done);
    try t.result(i.a, if (!(left.isNumber() and right.isNumber())) .any else if (i.op == .ushr) .number else .int);
}

fn combine(t: *Translator, op: bytecode.Op, otherwise: Label) Error!void {
    const a = &t.a;
    switch (op) {
        .bit_and => try a.alu(.dword, .and_, .rax, .rcx),
        .bit_or => try a.alu(.dword, .or_, .rax, .rcx),
        .bit_xor => try a.alu(.dword, .xor, .rax, .rcx),
        .shl => try a.shiftByCl(.dword, .shl, .rax),
        .shr => try a.shiftByCl(.dword, .sar, .rax),
        else => {
            try a.shiftByCl(.dword, .shr, .rax);
            try a.testRegister(.dword, .rax, .rax);
            try a.jumpIf(.sign, otherwise);
        },
    }
}

fn negate(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const known = t.know(i.b);
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .negate };
    try t.postpone(c);
    try t.loadRegister(.rax, i.b);
    try t.checkInt(.rax, known, c.entry);
    try a.testRegister(.dword, .rax, .rax);
    try a.jumpIf(.equal, c.entry);
    try a.move(.dword, .rcx, .rax);
    try a.negate(.rcx);
    try a.jumpIf(.overflow, c.entry);
    try a.move(.dword, .rax, .rcx);
    try t.tagInt();
    a.bind(c.done);
    try t.result(i.a, if (known.isNumber()) .number else .any);
}

fn increment(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const known = t.know(i.b);
    const c = try t.reloading();
    try t.loadRegister(.rax, i.b);
    try t.checkInt(.rax, known, c.entry);
    try a.aluImmediate(.dword, .add, .rax, if (i.op == .increment) 1 else -1);
    try a.jumpIf(.overflow, c.entry);
    try t.tagInt();
    a.bind(c.done);
    try t.result(i.a, if (known.isNumber()) .number else .any);
}

fn relationOf(op: bytecode.Op) Relation {
    return switch (op) {
        .lt, .jump_lt => .lt,
        .le, .jump_le => .le,
        .gt, .jump_gt => .gt,
        else => .ge,
    };
}

fn opposite(c: Assembler.Condition) Assembler.Condition {
    return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
}

fn finishCondition(t: *Translator, c: Assembler.Condition, wanted: bool, to: ?Label) Error!void {
    const actual = if (wanted) c else opposite(c);
    if (to) |l| try t.a.jumpIf(actual, l) else try t.booleanFrom(actual);
}

fn relational(t: *Translator, relation: Relation, x: u16, y: u16, wanted: bool, to: ?Label, d: u16) Error!void {
    const a = &t.a;
    const left = t.know(x);
    const right = t.know(y);
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .left = left, .right = right, .work = .{ .relation = .{ .relation = relation, .wanted = wanted, .target = to } } };
    try t.postpone(c);
    const condition: Assembler.Condition = switch (relation) {
        .lt => .less,
        .le => .less_equal,
        .gt => .greater,
        .ge => .greater_equal,
    };
    if (right == .constant and embeddable(right.constant)) {
        try t.loadRegister(.rax, x);
        try t.checkInt(.rax, left, c.entry);
        try a.aluImmediate(.dword, .cmp, .rax, right.constant);
    } else {
        try t.loadPair(x, y);
        try t.checkInt(.rax, left, c.entry);
        try t.checkInt(.rcx, right, c.entry);
        try a.alu(.dword, .cmp, .rax, .rcx);
    }
    try t.finishCondition(condition, wanted, to);
    a.bind(c.done);
    if (to == null) try t.result(d, .boolean);
}

fn strictEquality(t: *Translator, x: u16, y: u16, wanted: bool, to: ?Label, d: u16) Error!void {
    const a = &t.a;
    const left = t.know(x);
    const right = t.know(y);
    try t.loadPair(x, y);
    if (left.comparesByBits() or right.comparesByBits() or (left.isInt() and right.isInt())) {
        try a.alu(.qword, .cmp, .rax, .rcx);
        try t.finishCondition(.equal, wanted, to);
        if (to == null) try t.result(d, .boolean);
        return;
    }
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .left = left, .right = right, .work = .{ .strict = .{ .wanted = wanted, .target = to } } };
    try t.postpone(c);
    if (left.isInt() or right.isInt()) {
        try t.checkInt(.rax, left, c.entry);
        try t.checkInt(.rcx, right, c.entry);
        try a.alu(.dword, .cmp, .rax, .rcx);
        try t.finishCondition(.equal, wanted, to);
    } else {
        try a.alu(.qword, .cmp, .rax, .rcx);
        try a.jumpIf(.not_equal, c.entry);
        if (left == .string or right == .string) {
            try t.settle(to, wanted, true, c.done);
        } else {
            try a.immediate(.rdx, @backingInt(Value.nan));
            try a.alu(.qword, .cmp, .rax, .rdx);
            try t.finishCondition(.not_equal, wanted, to);
        }
    }
    a.bind(c.done);
    if (to == null) try t.result(d, .boolean);
}

fn compareNullish(t: *Translator) Error!void {
    try t.a.move(.qword, .rdx, .rax);
    try t.a.alu(.qword, .sub, .rdx, empty);
    try t.a.aluImmediate(.qword, .add, .rdx, 4);
    try t.a.aluImmediate(.qword, .cmp, .rdx, 1);
}

fn looseEquality(t: *Translator, x: u16, y: u16, wanted: bool, to: ?Label, d: u16) Error!void {
    const a = &t.a;
    const left = t.know(x);
    const right = t.know(y);
    if (left == .nullish or right == .nullish) {
        try t.loadRegister(.rax, if (right == .nullish) x else y);
        try t.compareNullish();
        try t.finishCondition(.below_equal, wanted, to);
        if (to == null) try t.result(d, .boolean);
        return;
    }
    const same = (left.isInt() and right.isInt()) or (left == .object and right == .object) or (left == .string and right == .string);
    if (same) return t.strictEquality(x, y, wanted, to, d);
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .{ .loose = .{ .wanted = wanted, .target = to } } };
    try t.postpone(c);
    try t.loadPair(x, y);
    try t.checkInt(.rax, left, c.entry);
    try t.checkInt(.rcx, right, c.entry);
    try a.alu(.dword, .cmp, .rax, .rcx);
    try t.finishCondition(.equal, wanted, to);
    a.bind(c.done);
    if (to == null) try t.result(d, .boolean);
}

fn truthiness(t: *Translator, x: u16, wanted: bool, to: ?Label, d: u16) Error!void {
    const a = &t.a;
    const known = t.know(x);
    try t.loadRegister(.rax, x);
    try a.lea(.rcx, special(.true));
    try a.alu(.qword, .cmp, .rax, .rcx);
    if (known == .boolean or known == .nullish) {
        try t.finishCondition(.equal, wanted, to);
        if (to == null) try t.result(d, .boolean);
        return;
    }
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .{ .truthy = .{ .wanted = wanted, .target = to } } };
    try t.postpone(c);
    const yes = if (wanted and to != null) to.? else c.done;
    const no = if (!wanted and to != null) to.? else c.done;
    if (to != null) {
        try a.jumpIf(.equal, yes);
        try a.aluImmediate(.qword, .sub, .rcx, 1);
        try a.alu(.qword, .cmp, .rax, .rcx);
        try a.jumpIf(.not_equal, c.entry);
        if (no != c.done) try a.jump(no);
    } else {
        const other = try a.label();
        try a.jumpIf(.not_equal, other);
        try a.lea(.rax, special(.boolean(wanted)));
        try a.jump(c.done);
        a.bind(other);
        try a.aluImmediate(.qword, .sub, .rcx, 1);
        try a.alu(.qword, .cmp, .rax, .rcx);
        try a.jumpIf(.not_equal, c.entry);
        try a.lea(.rax, special(.boolean(!wanted)));
    }
    a.bind(c.done);
    if (to == null) try t.result(d, .boolean);
}

fn jump(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const to = t.destination().?;
    if (i.bc() < 0) {
        const c = try t.slowly(.step);
        try a.load(.qword, .rax, at(machine, vm_offset.allocated));
        try a.aluMemory(.qword, .cmp, .rax, at(machine, vm_offset.threshold));
        try a.jumpIf(.above_equal, c.entry);
        try a.compareByte(at(machine, vm_offset.interrupt), 0);
        try a.jumpIf(.not_equal, c.entry);
        a.bind(c.done);
    }
    if (i.bc() != 0) try a.jump(to);
}

fn call(t: *Translator, i: Instruction, stub: usize) Error!void {
    const a = &t.a;
    const back = try a.label();
    try a.immediate(.rdx, t.index);
    try a.leaLabel(.rcx, back);
    if (i.op == .call) {
        try a.immediate(.r10, @intFromPtr(&t.sites[t.used_sites]));
        t.used_sites += 1;
        try a.immediate(.rsi, @as(u64, i.b) * 8);
        try a.immediate(.rdi, i.c);
        try a.immediate(.r8, i.a);
    } else if (i.op == .construct) {
        try a.immediate(.r10, @intFromPtr(&t.construct_sites[t.used_construct_sites]));
        t.used_construct_sites += 1;
        try a.immediate(.rsi, @as(u64, i.b) * 8);
        try a.immediate(.rdi, i.c);
        try a.immediate(.r8, i.a);
    } else if (i.op == .construct_spread) {
        try a.immediate(.r10, 0);
    }
    try a.jumpOut(stub);
    a.bind(back);
    t.learn(i.a, .any);
    t.hold(i.a);
}

fn ret(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const has_captured = t.captured.count() > 0 or t.has_eval;
    const can_construct = t.code.isConstructor();
    try t.loadRegister(.rax, i.a);
    try a.load(.qword, .rcx, at(.rsp, 0));
    if (has_captured) {
        const closed = try a.label();
        const close: Cold = .{ .entry = try a.label(), .done = closed, .index = t.index, .work = .finish_return };
        try t.postpone(close);
        try a.memoryImmediate(.qword, .cmp, at(.rcx, @offsetOf(Frame, "upvalues")), 0);
        try a.jumpIf(.not_equal, close.entry);
        a.bind(closed);
    }
    if (can_construct) {
        const constructed: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .construct_return };
        try t.postpone(constructed);
        try a.compareByte(at(.rcx, @offsetOf(Frame, "is_construct")), 0);
        try a.jumpIf(.not_equal, constructed.entry);
        a.bind(constructed.done);
    }
    try a.memoryImmediate(.dword, .sub, at(machine, vm_offset.depth), 1);
    try a.load(.qword, .rdx, at(.rcx, @offsetOf(Frame, "previous_top")));
    try a.store(.qword, at(machine, vm_offset.stack_top), .rdx);
    try a.load(.qword, .rdx, at(.rcx, @offsetOf(Frame, "previous_realm")));
    try a.store(.qword, at(machine, vm_offset.realm), .rdx);
    try a.compareByte(at(.rcx, @offsetOf(Frame, "is_entry")), 0);
    try a.jumpOutIf(.not_equal, t.vm.jit.shared.returned);
    try a.loadExtended(.zero_word, .rdx, at(.rcx, @offsetOf(Frame, "destination")));
    try a.aluImmediate(.qword, .sub, .rcx, @sizeOf(Frame));
    try a.store(.qword, at(.rsp, 0), .rcx);
    try a.load(.qword, registers, at(.rcx, @offsetOf(Frame, "registers")));
    try a.store(.qword, .{ .base = registers, .index = .rdx, .scale = 3 }, .rax);
    try a.load(.qword, .rdx, at(.rcx, @offsetOf(Frame, "return_address")));
    try a.testRegister(.qword, .rdx, .rdx);
    try a.jumpOutIf(.equal, t.vm.jit.shared.interpret);
    try a.jumpRegister(.rdx);
}

fn loadThis(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    if (t.code.strict or t.code.kind == .constructor) {
        try t.frameField(.rax, "this");
        return t.result(i.a, .any);
    }
    const c = try t.reloading();
    try t.frameField(.rax, "this");
    try t.checkTag(.rax, .rdx, stubs.object_tag, c.entry);
    a.bind(c.done);
    try t.result(i.a, .any);
}

fn iteratorNext(t: *Translator, i: Instruction) Error!void {
    const a = &t.a;
    const c: Cold = .{ .entry = try a.label(), .done = try a.label(), .index = t.index, .work = .{ .branch = t.destination().? } };
    try t.postpone(c);
    try a.load(.qword, .rcx, slot(@as(usize, i.b) + 1));
    try t.checkTag(.rcx, .rdx, stubs.int_tag, c.entry);
    try a.move(.dword, .rcx, .rcx);
    try a.load(.qword, .rsi, slot(i.b));
    try a.alu(.qword, .xor, .rsi, object_bits);
    try a.aluMemory(.dword, .cmp, .rcx, at(.rsi, @offsetOf(Object, "length")));
    try a.jumpIf(.above_equal, c.entry);
    try a.aluMemory(.dword, .cmp, .rcx, at(.rsi, @offsetOf(Object, "element_count")));
    try a.jumpIf(.above_equal, c.entry);
    try a.load(.qword, .rdx, at(.rsi, @offsetOf(Object, "elements")));
    try a.load(.qword, .rax, .{ .base = .rdx, .index = .rcx, .scale = 3 });
    try a.alu(.qword, .cmp, .rax, empty);
    try a.jumpIf(.equal, c.entry);
    try a.aluImmediate(.dword, .add, .rcx, 1);
    try a.alu(.qword, .or_, .rcx, int_bits);
    try a.store(.qword, slot(@as(usize, i.b) + 1), .rcx);
    try a.store(.qword, slot(i.a), .rax);
    a.bind(c.done);
    t.forget();
}

fn emitCold(t: *Translator, c: Cold) Error!void {
    const a = &t.a;
    a.bind(c.entry);
    const i = t.code.instructions[c.index];
    const next: i32 = @intCast(c.index + lengthAt(t.code, c.index));
    switch (c.work) {
        .helper => |name| {
            try t.callHelper(c.index, name);
            try a.jump(c.done);
        },
        .reload => {
            try t.callHelper(c.index, .step);
            try a.load(.qword, .rax, slot(i.a));
            try a.jump(c.done);
        },
        .branch => |to| {
            try t.callHelper(c.index, .step);
            try a.aluImmediate(.dword, .cmp, .rax, next);
            try a.jumpIf(.not_equal, to);
            try a.jump(c.done);
        },
        .loose => |r| {
            try t.callHelper(c.index, .looseEquals);
            try a.testRegister(.dword, .rax, .rax);
            try t.finishCondition(.not_equal, r.wanted, r.target);
            try a.jump(c.done);
        },
        .numeric => |op| {
            const slow = try a.label();
            try t.reloadPair(i.b, i.c);
            try t.toDouble(.xmm0, .rax, c.left, slow);
            try t.toDouble(.xmm1, .rcx, c.right, slow);
            try a.sse(switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
            }, .xmm0, .xmm1);
            try stubs.boxNumber(a);
            try a.jump(c.done);
            a.bind(slow);
            if (op == .add) try t.callHelper(c.index, .add) else {
                try t.callHelper(c.index, .step);
                try a.load(.qword, .rax, slot(i.a));
            }
            try a.jump(c.done);
        },
        .bitwise => |op| {
            const slow = try a.label();
            try t.reloadPair(i.b, i.c);
            try t.toInt32(.rax, c.left, slow);
            try t.toInt32(.rcx, c.right, slow);
            try t.combine(op, slow);
            try t.tagInt();
            try a.jump(c.done);
            a.bind(slow);
            try t.callHelper(c.index, .step);
            try a.load(.qword, .rax, slot(i.a));
            try a.jump(c.done);
        },
        .relation => |r| {
            const slow = try a.label();
            const x, const y = if (r.target != null) .{ i.a, i.b } else .{ i.b, i.c };
            try t.reloadPair(x, y);
            try t.toDouble(.xmm0, .rax, c.left, slow);
            try t.toDouble(.xmm1, .rcx, c.right, slow);
            const flipped = r.relation == .lt or r.relation == .le;
            try a.compareDouble(if (flipped) .xmm1 else .xmm0, if (flipped) .xmm0 else .xmm1);
            try t.finishCondition(if (r.relation == .lt or r.relation == .gt) .above else .above_equal, r.wanted, r.target);
            try a.jump(c.done);
            a.bind(slow);
            try t.callHelper(c.index, .step);
            if (r.target) |to| {
                try a.aluImmediate(.dword, .cmp, .rax, next);
                try a.jumpIf(.not_equal, to);
            } else try a.load(.qword, .rax, slot(i.a));
            try a.jump(c.done);
        },
        .negate => {
            const slow = try a.label();
            try a.load(.qword, .rax, slot(i.b));
            try t.toDouble(.xmm0, .rax, .any, slow);
            try a.fromXmm(.rax, .xmm0);
            try a.immediate(.rcx, 1 << 63);
            try a.alu(.qword, .xor, .rax, .rcx);
            try a.toXmm(.xmm0, .rax);
            try stubs.boxNumber(a);
            try a.jump(c.done);
            a.bind(slow);
            try t.callHelper(c.index, .step);
            try a.load(.qword, .rax, slot(i.a));
            try a.jump(c.done);
        },
        .truthy => |r| {
            const yes = try a.label();
            const no = try a.label();
            try a.move(.qword, .rdx, .rax);
            try a.shift(.qword, .shr, .rdx, 48);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.object_tag);
            try a.jumpIf(.equal, yes);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.special_tag);
            try a.jumpIf(.equal, no);
            const other = try a.label();
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.int_tag);
            try a.jumpIf(.not_equal, other);
            try a.testRegister(.dword, .rax, .rax);
            try a.jumpIf(.not_equal, yes);
            try a.jump(no);
            a.bind(other);
            try a.callOut(t.vm.jit.shared.truthy);
            try a.testRegister(.dword, .rax, .rax);
            try a.jumpIf(.not_equal, yes);
            a.bind(no);
            try t.settle(r.target, r.wanted, false, c.done);
            a.bind(yes);
            try t.settle(r.target, r.wanted, true, c.done);
        },
        .strict => |r| {
            const slow = try a.label();
            const diff_tags = try a.label();
            const pure = try a.label();
            const yes = try a.label();
            const no = try a.label();
            try a.alu(.qword, .cmp, .rax, .rcx);
            try a.jumpIf(.not_equal, slow);
            if (c.left != .string and c.right != .string) {
                try a.immediate(.rdx, @backingInt(Value.nan));
                try a.alu(.qword, .cmp, .rax, .rdx);
                try a.jumpIf(.equal, no);
            }
            try a.jump(yes);
            a.bind(slow);
            try a.move(.qword, .rdx, .rax);
            try a.shift(.qword, .shr, .rdx, 48);
            try a.move(.qword, .rsi, .rcx);
            try a.shift(.qword, .shr, .rsi, 48);
            try a.alu(.dword, .cmp, .rdx, .rsi);
            try a.jumpIf(.not_equal, diff_tags);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.string_tag);
            try a.jumpIf(.equal, pure);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.bigint_tag);
            try a.jumpIf(.equal, pure);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.int_tag);
            try a.jumpIf(.above_equal, no);
            try a.toXmm(.xmm0, .rax);
            try a.toXmm(.xmm1, .rcx);
            try a.compareDouble(.xmm0, .xmm1);
            try a.jumpIf(.parity, no);
            try a.jumpIf(.equal, yes);
            try a.jump(no);
            a.bind(diff_tags);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.int_tag);
            try a.jumpIf(.above, no);
            try a.aluImmediate(.dword, .cmp, .rsi, stubs.int_tag);
            try a.jumpIf(.above, no);
            try t.toDouble(.xmm0, .rax, .number, no);
            try t.toDouble(.xmm1, .rcx, .number, no);
            try a.compareDouble(.xmm0, .xmm1);
            try a.jumpIf(.parity, no);
            try a.jumpIf(.equal, yes);
            try a.jump(no);
            a.bind(pure);
            try a.callOut(t.vm.jit.shared.strict_equals);
            try a.testRegister(.dword, .rax, .rax);
            try a.jumpIf(.not_equal, yes);
            a.bind(no);
            try t.settle(r.target, r.wanted, false, c.done);
            a.bind(yes);
            try t.settle(r.target, r.wanted, true, c.done);
        },
        .typed_get => {
            const slow = try a.label();
            try a.compareByte(at(.rax, @offsetOf(Object, "class")), @backingInt(object.Class.typed_array));
            try a.jumpIf(.not_equal, slow);
            try a.callOut(t.vm.jit.shared.typed_get);
            try a.testRegister(.dword, .rdi, .rdi);
            try a.jumpIf(.not_equal, c.done);
            a.bind(slow);
            try t.callHelper(c.index, .getIndex);
            try a.jump(c.done);
        },
        .any_property => |slow| {
            t.index = c.index;
            try t.anyProperty(slow, c.done);
            try a.jump(c.done);
        },
        .any_store => |slow| {
            t.index = c.index;
            try t.anyStore(slow, c.done);
            try a.jump(c.done);
        },
        .find_property => {
            try a.immediate(.r9, c.index);
            try a.callOut(t.vm.jit.shared.find_property);
            try a.jump(c.done);
        },
        .string_property => |slow| {
            // Note: rax was already XORed with object_bits by toPointer; string_tag ^ object_tag = 0xFFFB ^ 0xFFFA = 1!
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.string_tag ^ stubs.object_tag);
            try a.jumpIf(.not_equal, slow);
            try t.cachePointer(i.cacheIndex());
            try a.immediate(.r9, c.index);
            try a.callOut(t.vm.jit.shared.find_string_property);
            try a.jump(c.done);
        },
        .find_store => {
            try a.immediate(.r9, c.index);
            try a.callOut(t.vm.jit.shared.find_store);
            try a.jump(c.done);
        },
        .find_string => {
            try t.cachePointer(i.cacheIndex());
            try a.immediate(.r9, c.index);
            try a.callOut(t.vm.jit.shared.find_string_property);
            try a.jump(c.done);
        },
        .find_store_index => {
            try t.reloadPair(i.a, i.b);
            try a.load(.qword, .rdx, slot(i.c));
            try a.immediate(.r9, c.index);
            try a.callOut(t.vm.jit.shared.find_store_index);
            try a.jump(c.done);
        },
        .find_index => {
            try t.reloadPair(i.b, i.c);
            try a.immediate(.r9, c.index);
            try a.callOut(t.vm.jit.shared.find_index);
            try a.jump(c.done);
        },
        .typed_set => {
            const slow = try a.label();
            try a.aluImmediate(.dword, .cmp, .rsi, @backingInt(object.Class.typed_array));
            try a.jumpIf(.not_equal, slow);
            try a.callOut(t.vm.jit.shared.typed_set);
            try a.testRegister(.dword, .rdi, .rdi);
            try a.jumpIf(.not_equal, c.done);
            a.bind(slow);
            try t.callHelper(c.index, .setIndex);
            try a.jump(c.done);
        },
        .finish_return => {
            try t.callHelper(c.index, .closeUpvalues);
            try a.load(.qword, .rax, slot(i.a));
            try a.load(.qword, .rcx, at(.rsp, 0));
            try a.jump(c.done);
        },
        .construct_return => {
            try a.move(.qword, .rdx, .rax);
            try a.shift(.qword, .shr, .rdx, 48);
            try a.aluImmediate(.dword, .cmp, .rdx, stubs.object_tag);
            try a.jumpIf(.equal, c.done);
            if (t.code.is_derived) return t.bail(c.index);
            try a.load(.qword, .rax, at(.rcx, @offsetOf(Frame, "this")));
            try a.jump(c.done);
        },
    }
}

fn settle(t: *Translator, to: ?Label, wanted: bool, actual: bool, done: Label) Error!void {
    if (to) |l| return t.a.jump(if (wanted == actual) l else done);
    try t.a.lea(.rax, special(.boolean(wanted == actual)));
    try t.a.jump(done);
}

fn reloadPair(t: *Translator, left: u16, right: u16) Error!void {
    try t.a.load(.qword, .rax, slot(left));
    try t.a.load(.qword, .rcx, slot(right));
}
