const std = @import("std");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Value = @import("value.zig").Value;
const string = @import("string.zig");
const String = string.String;
const object = @import("object.zig");
const Object = object.Object;
const bytecode = @import("bytecode.zig");
const Closure = bytecode.Closure;
const Code = bytecode.Code;
const Instruction = bytecode.Instruction;
const BigInt = @import("bigint.zig").BigInt;
const number = @import("number.zig");
const generator = @import("generator.zig");
const jit = @import("jit.zig");
const function = @import("function.zig");
const object_builtins = @import("builtins/object.zig");
const promise = @import("promise.zig");
const typed_array = @import("typed_array.zig");

pub fn run(vm: *Vm, pending: ?Value) Error!Value {
    if (pending) |v| {
        vm.exception = v;
        if (!vm.handleException()) return error.JsException;
    }
    while (true) {
        return begin(vm) catch |err| {
            switch (err) {
                error.JsException => {},
                error.OutOfMemory => {
                    vm.collect();
                    vm.exception = .object(try vm.newError(.range_error, "Out of memory"));
                },
                error.Terminated => {
                    while (true) {
                        const f = &vm.frames[vm.depth - 1];
                        const is_entry = f.is_entry;
                        Vm.closeUpvalues(f, 0);
                        vm.popFrame();
                        if (is_entry) return err;
                    }
                },
            }
            if (!vm.handleException()) return error.JsException;
            continue;
        };
    }
}

inline fn begin(vm: *Vm) Error!Value {
    if (jit.enabled) {
        const frame = &vm.frames[vm.depth - 1];
        if (frame.pc == 0) _ = jit.warm(vm, frame.code, call_heat);
        const target = jit.entry(frame.code, frame.pc);
        if (target != 0) switch (jit.enter(vm, frame, target)) {
            .interpret => {},
            .returned => return vm.jit.result,
            .failed => return vm.jit.failure,
        };
    }
    return execute(false, vm);
}

const specials = [_]Value{ .undefined, .null, .false, .true, .empty };

inline fn topFrame(vm: *Vm) struct { *Vm.Frame, [*]Value, *Code, [*]const Instruction, [*]*bytecode.Upvalue } {
    const frame = &vm.frames[vm.depth - 1];
    return .{ frame, frame.registers, frame.code, frame.code.instructions.ptr, frame.closure.upvalues().ptr };
}

inline fn fetch(comptime single: bool, instructions: [*]const Instruction, pc: usize) Instruction {
    return if (single) .{ .op = .leave } else instructions[pc];
}

pub noinline fn step(vm: *Vm) Error!u32 {
    _ = try execute(true, vm);
    return vm.frames[vm.depth - 1].pc;
}

fn execute(comptime single: bool, vm: *Vm) Error!Value {
    var frame, var regs, var code, var instructions, var upvalues = topFrame(vm);
    var pc: usize = frame.pc;
    errdefer frame.pc = @intCast(pc);
    var native: usize = 0;
    var fresh = true;

    while (true) {
        var i: Instruction = if (single and !fresh) .{ .op = .leave } else instructions[pc];
        if (single) fresh = false;
        pc += 1;
        sw: switch (i.op) {
            .leave => if (single) {
                frame.pc = @intCast(pc - 1);
                return .undefined;
            } else unreachable,
            .enter_native => if (!single and jit.enabled) {
                const outcome = jit.enter(vm, frame, native);
                native = 0;
                switch (outcome) {
                    .interpret => {},
                    .returned => return vm.jit.result,
                    .failed => {
                        frame = &vm.frames[vm.depth - 1];
                        pc = frame.pc;
                        return vm.jit.failure;
                    },
                }
                frame, regs, code, instructions, upvalues = topFrame(vm);
                pc = frame.pc;
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            } else unreachable,
            .data, .nop => {},
            .load_constant => {
                regs[i.a] = code.constants[i.index()];
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .load_int => {
                regs[i.a] = .int(i.bc());
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .load_value => {
                regs[i.a] = specials[i.x];
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .move => {
                regs[i.a] = regs[i.b];
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .get_upvalue => {
                regs[i.a] = upvalues[i.b].location.*;
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .set_upvalue => {
                upvalues[i.a].location.* = regs[i.b];
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .check_initialized => {
                if (i.x == 1) {
                    if (regs[i.a] != .empty) {
                        frame.pc = @intCast(pc);
                        return vm.throwError(.reference_error, "Super constructor may only be called once", .{});
                    }
                } else if (regs[i.a] == .empty) {
                    @branchHint(.cold);
                    frame.pc = @intCast(pc);
                    return throwUninitialized(vm, code.constants[i.index()]);
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .throw_constant => {
                frame.pc = @intCast(pc);
                return vm.throwType("Assignment to constant variable.", .{});
            },
            .get_global => {
                const cache = &code.caches[i.index()];
                if (cache.holder) |h| if (h.shape == cache.shape and cache.epoch == vm.realm.global_epoch) {
                    const v = h.slot(cache.slot).*;
                    if (v != .empty) {
                        regs[i.a] = v;
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                };
                frame.pc = @intCast(pc);
                regs[i.a] = try getGlobal(vm, cache, i.x == 1);
            },
            .set_global => {
                const cache = &code.caches[i.index()];
                if (cache.holder) |h| if (h.shape == cache.shape and cache.epoch == vm.realm.global_epoch) {
                    const slot = h.slot(cache.slot);
                    if (slot.* != .empty) {
                        slot.* = regs[i.a];
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                };
                frame.pc = @intCast(pc);
                try setGlobal(vm, cache, regs[i.a], i.x == 1);
            },
            .init_global => {
                frame.pc = @intCast(pc);
                const key = code.caches[i.index()].key;
                const l = vm.realm.lexicals;
                if (l.shape.find(key)) |e| l.slot(e.slot).* = regs[i.a] else try vm.setProperty(.object(vm.realm.global), key, regs[i.a], false);
            },
            .declare_global => {
                frame.pc = @intCast(pc);
                try declareGlobal(vm, code.caches[i.index()].key, i.x, regs[i.a]);
            },
            .get_property => {
                const base = regs[i.b];
                const cache = &code.caches[i.cacheIndex()];
                if (base.isObject()) {
                    const o = base.asObject();
                    if (o.shape == cache.shape) {
                        if (cache.holder) |h| {
                            if (cache.epoch == vm.heap.prototype_epoch) {
                                regs[i.a] = h.slot(cache.slot).*;
                                i = fetch(single, instructions, pc);
                                pc += 1;
                                continue :sw i.op;
                            }
                        } else {
                            const v = o.slot(cache.slot).*;
                            if (v != .empty) {
                                regs[i.a] = v;
                                i = fetch(single, instructions, pc);
                                pc += 1;
                                continue :sw i.op;
                            }
                        }
                    }
                }
                frame.pc = @intCast(pc);
                regs[i.a] = try vm.getCached(base, cache);
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .set_property => {
                const base = regs[i.a];
                const cache = &code.caches[i.cacheIndex()];
                if (base.isObject()) {
                    const o = base.asObject();
                    if (o.shape == cache.shape) {
                        if (cache.next_shape) |next| {
                            if (cache.epoch == vm.heap.prototype_epoch and o.extensible) {
                                try o.reserveSlots(&vm.heap, cache.slot + 1);
                                o.shape = next;
                                o.slot(cache.slot).* = regs[i.b];
                                if (o.is_prototype) vm.heap.prototype_epoch +%= 1;
                                i = fetch(single, instructions, pc);
                                pc += 1;
                                continue :sw i.op;
                            }
                        } else {
                            o.slot(cache.slot).* = regs[i.b];
                            i = fetch(single, instructions, pc);
                            pc += 1;
                            continue :sw i.op;
                        }
                    }
                }
                frame.pc = @intCast(pc);
                try vm.setCached(base, cache, regs[i.b], code.strict);
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .get_index => {
                const base = regs[i.b];
                const key = regs[i.c];
                if (base.isObject() and key.isInt()) {
                    const o = base.asObject();
                    const n: u32 = @bitCast(key.asInt());
                    if (n < o.element_count and o.class != .proxy) {
                        const v = o.elements[n];
                        if (v != .empty) {
                            regs[i.a] = v;
                            i = fetch(single, instructions, pc);
                            pc += 1;
                            continue :sw i.op;
                        }
                    }
                    if (o.class == .typed_array) if (typed_array.fastGet(o, n)) |v| {
                        regs[i.a] = v;
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    };
                }
                frame.pc = @intCast(pc);
                regs[i.a] = try getIndex(vm, base, key);
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .set_index => {
                const base = regs[i.a];
                const key = regs[i.b];
                if (base.isObject() and key.isInt()) {
                    const o = base.asObject();
                    const n: u32 = @bitCast(key.asInt());
                    if (n < o.element_count and o.elements[n] != .empty and (o.class == .array or o.class == .object)) {
                        o.elements[n] = regs[i.c];
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                    if (o.class == .array and n == o.element_count and n == o.length and vm.hasFastIteration(o) and o.extensible and o.length_writable) {
                        try o.setElement(&vm.heap, n, regs[i.c]);
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                    if (o.class == .typed_array and typed_array.fastSet(o, n, regs[i.c])) {
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                }
                frame.pc = @intCast(pc);
                try setIndex(vm, frame, i);
            },
            .get_super => {
                frame.pc = @intCast(pc);
                const home = frame.closure.home orelse return vm.throwError(.syntax_error, "'super' keyword unexpected here", .{});
                const p = home.shape.prototype;
                const key = try vm.toKey(regs[i.c]);
                regs[i.a] = if (p) |x| try vm.getFrom(x, key, regs[i.b]) else return vm.throwType("Cannot read properties of null", .{});
            },
            .set_super => {
                frame.pc = @intCast(pc);
                const home = frame.closure.home orelse return vm.throwError(.syntax_error, "'super' keyword unexpected here", .{});
                const key = try vm.toKey(regs[i.b]);
                const p = home.shape.prototype orelse return vm.throwType("Cannot set properties of null", .{});
                if (!try vm.setOn(p, key, regs[i.c], regs[i.a]) and code.strict) return vm.throwKey("Cannot assign to read only property '{s}' of object", key);
            },
            .get_private => {
                const base = regs[i.b];
                const key = regs[i.c];
                const e = if (base.isObject()) base.asObject().shape.find(key) else null;
                frame.pc = @intCast(pc);
                const entry = e orelse return vm.throwKey("Cannot read private member {s} from an object whose class did not declare it", key);
                const v = base.asObject().slot(entry.slot).*;
                if (entry.flags.accessor) {
                    const getter = v.asCell(object.Accessor).getter orelse return vm.throwKey("'{s}' was defined without a getter", key);
                    regs[i.a] = try vm.call(.object(getter), base, &.{});
                } else regs[i.a] = v;
            },
            .set_private => {
                const base = regs[i.a];
                const key = regs[i.b];
                frame.pc = @intCast(pc);
                const e = (if (base.isObject()) base.asObject().shape.find(key) else null) orelse
                    return vm.throwKey("Cannot write private member {s} to an object whose class did not declare it", key);
                const slot = base.asObject().slot(e.slot);
                if (e.flags.accessor) {
                    const setter = slot.asCell(object.Accessor).setter orelse return vm.throwKey("'{s}' was defined without a setter", key);
                    _ = try vm.call(.object(setter), base, &.{regs[i.c]});
                } else {
                    if (!e.flags.writable) return vm.throwKey("Private method '{s}' is not writable", key);
                    slot.* = regs[i.c];
                }
            },
            .define_private => {
                frame.pc = @intCast(pc);
                const o = regs[i.a].asObject();
                const key = regs[i.b];
                if (i.x & 6 != 0) {
                    const f = regs[i.c].asObject();
                    if (o.shape.find(key)) |e| {
                        const a = o.slot(e.slot).asCell(object.Accessor);
                        const slot = if (i.x & 2 != 0) &a.getter else &a.setter;
                        if (slot.* != null) return vm.throwKey("Cannot initialize {s} twice on the same object", key);
                        slot.* = f;
                    } else {
                        const a = try vm.heap.create(object.Accessor);
                        a.* = if (i.x & 2 != 0) .{ .getter = f } else .{ .setter = f };
                        try o.addProperty(&vm.heap, key, .cell(a), .{ .accessor = true });
                    }
                } else {
                    if (o.shape.find(key) != null) return vm.throwKey("Cannot initialize {s} twice on the same object", key);
                    try o.addProperty(&vm.heap, key, regs[i.c], .{ .writable = i.x & 8 == 0 });
                }
            },
            .has_private => {
                frame.pc = @intCast(pc);
                if (!regs[i.b].isObject()) return vm.throwType("Cannot use 'in' operator to search for a private field in a non-object", .{});
                regs[i.a] = .boolean(regs[i.b].asObject().shape.find(regs[i.c]) != null);
            },
            .delete_index => {
                const base = regs[i.b];
                frame.pc = @intCast(pc);
                if (base.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
                const key = try vm.toKey(regs[i.c]);
                const ok = try vm.deleteOwn(try vm.toObject(base), key);
                if (!ok and code.strict) return vm.throwKey("Cannot delete property '{s}'", key);
                regs[i.a] = .boolean(ok);
            },
            .delete_global => {
                frame.pc = @intCast(pc);
                const key = code.caches[i.index()].key;
                regs[i.a] = .boolean(vm.realm.lexicals.shape.find(key) == null and try vm.deleteOwn(vm.realm.global, key));
            },
            .add => {
                const a = regs[i.b];
                const b = regs[i.c];
                if (a.isInt() and b.isInt()) {
                    const r, const overflow = @addWithOverflow(a.asInt(), b.asInt());
                    if (overflow == 0) {
                        regs[i.a] = .int(r);
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                }
                if (a.isNumber() and b.isNumber()) regs[i.a] = .number(a.asNumber() + b.asNumber()) else {
                    frame.pc = @intCast(pc);
                    regs[i.a] = try add(vm, a, b);
                }
            },
            .sub => {
                const a = regs[i.b];
                const b = regs[i.c];
                if (a.isInt() and b.isInt()) {
                    const r, const overflow = @subWithOverflow(a.asInt(), b.asInt());
                    if (overflow == 0) {
                        regs[i.a] = .int(r);
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                }
                regs[i.a] = if (a.isNumber() and b.isNumber()) .number(a.asNumber() - b.asNumber()) else blk: {
                    frame.pc = @intCast(pc);
                    break :blk try arithmetic(vm, .sub, a, b);
                };
            },
            .mul => {
                const a = regs[i.b];
                const b = regs[i.c];
                regs[i.a] = if (a.isNumber() and b.isNumber()) .number(a.asNumber() * b.asNumber()) else blk: {
                    frame.pc = @intCast(pc);
                    break :blk try arithmetic(vm, .mul, a, b);
                };
            },
            .div => {
                const a = regs[i.b];
                const b = regs[i.c];
                regs[i.a] = if (a.isNumber() and b.isNumber()) .number(a.asNumber() / b.asNumber()) else blk: {
                    frame.pc = @intCast(pc);
                    break :blk try arithmetic(vm, .div, a, b);
                };
            },
            .mod => {
                const a = regs[i.b];
                const b = regs[i.c];
                if (a.isInt() and b.isInt() and a.asInt() >= 0 and b.asInt() > 0) {
                    regs[i.a] = .int(@rem(a.asInt(), b.asInt()));
                } else regs[i.a] = if (a.isNumber() and b.isNumber()) .number(remainder(a.asNumber(), b.asNumber())) else blk: {
                    frame.pc = @intCast(pc);
                    break :blk try arithmetic(vm, .mod, a, b);
                };
            },
            .exp => {
                frame.pc = @intCast(pc);
                regs[i.a] = try arithmetic(vm, .exp, regs[i.b], regs[i.c]);
            },
            inline .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => |op| {
                const a = regs[i.b];
                const b = regs[i.c];
                if (a.isNumber() and b.isNumber()) {
                    const x = if (a.isInt()) a.asInt() else number.toInt32(a.asDouble());
                    const y = if (b.isInt()) b.asInt() else number.toInt32(b.asDouble());
                    regs[i.a] = bitwise(op, x, y);
                } else {
                    frame.pc = @intCast(pc);
                    regs[i.a] = try bitwiseSlow(vm, op, a, b);
                }
            },
            .eq, .ne => {
                frame.pc = @intCast(pc);
                regs[i.a] = .boolean(try vm.looseEquals(regs[i.b], regs[i.c]) == (i.op == .eq));
            },
            .seq => {
                regs[i.a] = .boolean(regs[i.b].strictEquals(regs[i.c]));
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .sne => {
                regs[i.a] = .boolean(!regs[i.b].strictEquals(regs[i.c]));
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            inline .lt, .le, .gt, .ge => |op| {
                regs[i.a] = .boolean(try relation(vm, frame, pc, op, regs[i.b], regs[i.c]));
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .in => {
                frame.pc = @intCast(pc);
                if (!regs[i.c].isObject()) return vm.throwType("Cannot use 'in' operator to search for a key in a non-object", .{});
                regs[i.a] = .boolean(try vm.hasProperty(regs[i.c].asObject(), try vm.toKey(regs[i.b])));
            },
            .instanceof => {
                frame.pc = @intCast(pc);
                regs[i.a] = .boolean(try vm.instanceOf(regs[i.b], regs[i.c]));
            },
            .negate => {
                const v = regs[i.b];
                if (v.isNumber()) regs[i.a] = .number(-v.asNumber()) else {
                    frame.pc = @intCast(pc);
                    const n = try vm.toNumeric(v);
                    regs[i.a] = if (n.isBigInt()) .bigint(try n.asBigInt().negate(&vm.heap)) else .number(-n.asNumber());
                }
            },
            .not => {
                regs[i.a] = .boolean(!regs[i.b].truthy());
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .bit_not => {
                frame.pc = @intCast(pc);
                const n = try vm.toNumeric(regs[i.b]);
                if (n.isBigInt()) {
                    const one = try BigInt.fromInt(&vm.heap, -1);
                    regs[i.a] = .bigint(BigInt.apply(&vm.heap, .sub, one, n.asBigInt()) catch return error.OutOfMemory);
                } else regs[i.a] = .int(~try vm.toInt32(n));
            },
            .typeof => {
                regs[i.a] = vm.typeofName(regs[i.b]);
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .to_number => {
                const v = regs[i.b];
                frame.pc = @intCast(pc);
                regs[i.a] = if (v.isNumber()) v else .number(try vm.toNumber(v));
            },
            .to_numeric => {
                frame.pc = @intCast(pc);
                regs[i.a] = try vm.toNumeric(regs[i.b]);
            },
            .to_string => {
                frame.pc = @intCast(pc);
                const v = regs[i.b];
                if (v.isSymbol()) return vm.throwType("Cannot convert a Symbol value to a string", .{});
                regs[i.a] = .string(try vm.toString(v));
            },
            .to_key => {
                frame.pc = @intCast(pc);
                if (i.x == 1 and regs[i.c].isNullish()) return vm.throwType("Cannot read properties of {s}", .{if (regs[i.c] == .null) "null" else "undefined"});
                regs[i.a] = try vm.toKey(regs[i.b]);
            },
            .increment, .decrement => {
                const v = regs[i.b];
                const delta: i32 = if (i.op == .increment) 1 else -1;
                if (v.isInt()) {
                    const r, const overflow = @addWithOverflow(v.asInt(), delta);
                    if (overflow == 0) {
                        regs[i.a] = .int(r);
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                }
                frame.pc = @intCast(pc);
                const n = try vm.toNumeric(v);
                regs[i.a] = if (n.isBigInt()) try add(vm, n, .bigint(try .fromInt(&vm.heap, delta))) else .number(n.asNumber() + @as(f64, @floatFromInt(delta)));
            },
            .jump => {
                const offset = i.bc();
                pc = @intCast(@as(i64, @intCast(pc)) + offset);
                if (offset < 0 and (vm.heap.shouldCollect() or vm.isStopped())) {
                    try vm.poll();
                    vm.collect();
                }
                if (!single and jit.enabled and offset < 0 and jit.warm(vm, code, 1)) {
                    frame.pc = @intCast(pc);
                    native = jit.entry(code, pc);
                    if (native != 0) i = .{ .op = .enter_native };
                    if (native != 0) continue :sw i.op;
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_if_true => {
                if (regs[i.a].truthy()) {
                    pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_if_false => {
                if (!regs[i.a].truthy()) {
                    pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_if_nullish => {
                if (regs[i.a].isNullish()) {
                    pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_if_undefined => {
                if (regs[i.a] == .undefined) {
                    pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_if_defined => {
                if (regs[i.a] != .undefined) {
                    pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            inline .jump_lt, .jump_le, .jump_gt, .jump_ge => |op| {
                const relational = switch (op) {
                    .jump_lt => .lt,
                    .jump_le => .le,
                    .jump_gt => .gt,
                    else => .ge,
                };
                const r = try relation(vm, frame, pc, relational, regs[i.a], regs[i.b]);
                pc += 1;
                if (r == (i.x != 0)) pc = @intCast(@as(i64, @intCast(pc)) + instructions[pc - 1].bc());
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_seq => {
                const r = regs[i.a].strictEquals(regs[i.b]);
                pc += 1;
                if (r == (i.x != 0)) pc = @intCast(@as(i64, @intCast(pc)) + instructions[pc - 1].bc());
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .jump_eq => {
                frame.pc = @intCast(pc);
                const r = try vm.looseEquals(regs[i.a], regs[i.b]);
                pc += 1;
                if (r == (i.x != 0)) pc = @intCast(@as(i64, @intCast(pc)) + instructions[pc - 1].bc());
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .direct_eval => {
                frame.pc = @intCast(pc);
                const callee_v = regs[i.b];
                const count = i.x;
                if (callee_v.isObject() and callee_v.asObject() == vm.realm.get(.eval)) {
                    regs[i.a] = try vm.directEval(frame, i.c, if (count > 0) regs[i.b + 2] else .undefined);
                } else {
                    regs[i.a] = try vm.call(callee_v, regs[i.b + 1], regs[i.b + 2 .. i.b + 2 + count]);
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .call => {
                if (single) unreachable;
                frame.pc = @intCast(pc);
                if (try beginCall(vm, frame, i)) {
                    frame, regs, code, instructions, upvalues = topFrame(vm);
                    pc = 0;
                    if (jit.enabled and jit.warm(vm, code, call_heat)) {
                        native = jit.entry(code, 0);
                        i = .{ .op = .enter_native };
                        continue :sw i.op;
                    }
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .call_spread => {
                frame.pc = @intCast(pc);
                if (!Vm.isCallable(regs[i.b])) return throwNotCallable(vm, code, @intCast(pc - 1), regs[i.b]);
                regs[i.a] = try vm.call(regs[i.b], regs[i.b + 1], try denseArguments(vm, regs[i.b + 2]));
            },
            .construct, .construct_spread => {
                if (single) unreachable;
                frame.pc = @intCast(pc);
                if (try beginConstruct(vm, frame, i)) {
                    frame, regs, code, instructions, upvalues = topFrame(vm);
                    pc = 0;
                    if (jit.enabled and jit.warm(vm, code, call_heat)) {
                        native = jit.entry(code, 0);
                        i = .{ .op = .enter_native };
                        continue :sw i.op;
                    }
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .super_call, .super_call_spread => {
                const parent = regs[i.b].asObject().shape.prototype;
                frame.pc = @intCast(pc);
                const args = if (i.op == .super_call) regs[i.b + 2 ..][0..i.c] else try denseArguments(vm, regs[i.b + 2]);
                if (parent == null or !Vm.isConstructor(.object(parent.?))) return vm.throwType("Super constructor is not a constructor", .{});
                regs[i.a] = try vm.construct(.object(parent.?), args, regs[i.b + 1]);
            },
            .ret => {
                if (single) unreachable;
                var v = regs[i.a];
                if (frame.upvalues != null) Vm.closeUpvalues(frame, 0);
                if (frame.is_construct and !v.isObject()) {
                    if (code.is_derived) {
                        frame.pc = @intCast(pc);
                        return vm.throwType("Derived constructors may only return object or undefined", .{});
                    }
                    v = frame.this;
                }
                const is_entry = frame.is_entry;
                const destination = frame.destination;
                vm.popFrame();
                if (is_entry) return v;
                frame, regs, code, instructions, upvalues = topFrame(vm);
                pc = frame.pc;
                regs[destination] = v;
                if (jit.enabled) {
                    vm.jit.result = v;
                    native = if (frame.return_address != 0) frame.return_address else jit.entry(code, pc);
                    if (native != 0) i = .{ .op = .enter_native };
                    if (native != 0) continue :sw i.op;
                }
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .throw => {
                frame.pc = @intCast(pc);
                return vm.throw(regs[i.a]);
            },
            .rethrow => {
                vm.exception = regs[i.a];
                return error.JsException;
            },
            .new_object => regs[i.a] = .object(try vm.newObject()),
            .new_array => {
                const o = try vm.newObjectFrom(.array_prototype, .array);
                if (i.index() > 0) try o.reserveElements(&vm.heap, i.index());
                regs[i.a] = .object(o);
            },
            .array_push => try regs[i.a].asObject().push(&vm.heap, regs[i.b]),
            .array_hole => {
                const o = regs[i.a].asObject();
                try o.push(&vm.heap, .empty);
            },
            .array_spread => {
                frame.pc = @intCast(pc);
                const Context = struct { vm: *Vm, o: *Object };
                try vm.iterate(regs[i.b], Context{ .vm = vm, .o = regs[i.a].asObject() }, struct {
                    fn each(c: Context, v: Value) Error!void {
                        try c.o.push(&c.vm.heap, v);
                    }
                }.each);
            },
            .define_field => {
                const o = regs[i.a].asObject();
                const cache = &code.caches[i.cacheIndex()];
                if (o.shape == cache.shape) {
                    try o.reserveSlots(&vm.heap, cache.slot + 1);
                    o.shape = cache.next_shape.?;
                    o.slot(cache.slot).* = regs[i.b];
                    i = fetch(single, instructions, pc);
                    pc += 1;
                    continue :sw i.op;
                }
                frame.pc = @intCast(pc);
                try defineField(vm, frame, i);
            },
            .define_index => {
                frame.pc = @intCast(pc);
                const key = try vm.toKey(regs[i.b]);
                try vm.define(regs[i.a].asObject(), key, regs[i.c], .data);
            },
            .define_method => {
                frame.pc = @intCast(pc);
                const o = regs[i.a].asObject();
                const key = try vm.toKey(regs[i.b]);
                const flags: object.Flags = .{ .writable = true, .configurable = true, .enumerable = i.x & 1 != 0 };
                const f = regs[i.c].asObject();
                if (i.x & 2 != 0) try vm.defineAccessor(o, key, f, null, flags) else if (i.x & 4 != 0) try vm.defineAccessor(o, key, null, f, flags) else try vm.define(o, key, .object(f), flags);
            },
            .set_literal_prototype => {
                frame.pc = @intCast(pc);
                const v = regs[i.b];
                if (v.isObject() or v == .null) try regs[i.a].asObject().setPrototypeRaw(&vm.heap, v.toObjectOrNull());
            },
            .copy_properties => {
                frame.pc = @intCast(pc);
                const excluded: []const Value = if (i.x == 1) regs[i.c..][0..instructions[pc].a] else &.{};
                if (i.x == 1) pc += 1;
                try copyProperties(vm, regs[i.a].asObject(), regs[i.b], excluded);
            },
            .closure => regs[i.a] = .object(try vm.newClosure(code.functions[i.index()], frame)),
            .set_home => regs[i.a].asObject().cell(Closure).home = regs[i.b].asObject(),
            .set_name => {
                frame.pc = @intCast(pc);
                try setName(vm, regs[i.a].asObject(), regs[i.b], i.x);
            },
            .class => {
                frame.pc = @intCast(pc);
                try defineClass(vm, frame, code.functions[instructions[pc].index()], regs[i.a..], if (i.x == 1) regs[i.b] else .empty);
                pc += 1;
            },
            .set_fields => regs[i.a].asObject().cell(Closure).fields = regs[i.b].asObject(),
            .init_fields => if (regs[i.b].asObject().cell(Closure).fields) |f| {
                frame.pc = @intCast(pc);
                _ = try vm.call(.object(f), regs[i.a], &.{});
            },
            .new_private_name => {
                const s = try vm.heap.create(string.Symbol);
                s.* = .{ .description = code.constants[i.index()].asString(), .private = true };
                regs[i.a] = .symbol(s);
            },
            .regexp => {
                frame.pc = @intCast(pc);
                const r = code.regexps[i.index()];
                regs[i.a] = .object(try @import("regexp.zig").create(vm, r.pattern, r.flags));
            },
            .template_object => {
                frame.pc = @intCast(pc);
                regs[i.a] = .object(try templateObject(vm, &code.templates[i.index()]));
            },
            .load_this => {
                regs[i.a] = if (code.strict or frame.this.isObject() or code.kind == .constructor) frame.this else if (frame.this.isNullish()) vm.realm.this else .object(try vm.toObject(frame.this));
                i = fetch(single, instructions, pc);
                pc += 1;
                continue :sw i.op;
            },
            .load_callee => regs[i.a] = .object(frame.callee),
            .load_new_target => regs[i.a] = frame.new_target,
            .create_arguments => regs[i.a] = .object(try createArguments(vm, frame)),
            .create_rest => regs[i.a] = .object(try vm.newArray(if (frame.arguments.len > i.b) frame.arguments[i.b..] else &.{})),
            .get_iterator => {
                frame.pc = @intCast(pc);
                try getIterator(vm, regs[i.a..], regs[i.b], i.x == 1);
            },
            .iterator_next => {
                const base = regs[i.b..];
                pc += 1;
                frame.pc = @intCast(pc);
                if (base[1].isInt()) {
                    const o = base[0].asObject();
                    const n: u32 = @intCast(base[1].asInt());
                    if (n < o.length) {
                        base[1] = .int(@intCast(n + 1));
                        regs[i.a] = if (n < o.element_count and o.elements[n] != .empty) o.elements[n] else try vm.get(base[0], .int(@intCast(n)));
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                } else {
                    const r = try vm.call(base[1], base[0], &.{});
                    if (!r.isObject()) return vm.throwType("Iterator result is not an object", .{});
                    if (!(try vm.get(r, vm.name(.done))).truthy()) {
                        regs[i.a] = try vm.get(r, vm.name(.value));
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                }
                base[2] = .true;
                pc = @intCast(@as(i64, @intCast(pc)) + instructions[pc - 1].bc());
            },
            .iterator_step => {
                frame.pc = @intCast(pc);
                if (i.x == 1) {
                    const list = try vm.newArray(&.{});
                    regs[i.a] = .object(list);
                    while (try iteratorStep(vm, regs[i.b..])) |v| try list.push(&vm.heap, v);
                } else regs[i.a] = try iteratorStep(vm, regs[i.b..]) orelse .undefined;
            },
            .iterator_close => {
                frame.pc = @intCast(pc);
                const base = regs[i.a..];
                if (i.x == 2) regs[i.b] = .undefined;
                if (base[2] == .true or base[1].isInt()) continue;
                base[2] = .true;
                if (i.x == 1) {
                    if (regs[i.b] == .generator_return) {
                        const f = try vm.getMethod(base[0], vm.name(.@"return")) orelse continue;
                        const r = try vm.call(f, base[0], &.{});
                        if (!r.isObject()) return vm.throwType("Iterator result is not an object", .{});
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                    const f = vm.getMethod(base[0], vm.name(.@"return")) catch continue orelse continue;
                    _ = vm.call(f, base[0], &.{}) catch |err| if (err != error.JsException) return err;
                    i = fetch(single, instructions, pc);
                    pc += 1;
                    continue :sw i.op;
                }
                const f = try vm.getMethod(base[0], vm.name(.@"return")) orelse continue;
                const r = try vm.call(f, base[0], &.{});
                if (i.x == 2) regs[i.b] = r else if (!r.isObject()) return vm.throwType("Iterator result is not an object", .{});
            },
            .iterator_result_value => {
                frame.pc = @intCast(pc);
                const r = regs[i.b];
                if (!r.isObject()) return vm.throwType("Iterator result is not an object", .{});
                regs[i.c] = .boolean((try vm.get(r, vm.name(.done))).truthy());
                regs[i.a] = try vm.get(r, vm.name(.value));
            },
            .for_in_start => {
                frame.pc = @intCast(pc);
                regs[i.a] = try generator.ForIn.start(vm, regs[i.b]);
            },
            .for_in_next => {
                frame.pc = @intCast(pc);
                pc += 1;
                if (try regs[i.b].asCell(generator.ForIn).next(vm)) |key| regs[i.a] = key else pc = @intCast(@as(i64, @intCast(pc)) + instructions[pc - 1].bc());
            },
            .initial_yield, .yield, .await => {
                if (single) unreachable;
                const v = if (i.op == .initial_yield) Value.undefined else regs[i.b];
                frame.pc = @intCast(pc);
                generator.suspendFrame(vm, frame, switch (i.op) {
                    .await => .await,
                    .yield => if (i.x == 1) .delegate else .yield,
                    else => .initial,
                }, i.a);
                return v;
            },
            .resume_yield => {
                const mode = frame.resume_mode;
                frame.resume_mode = .next;
                switch (mode) {
                    .next => pc = @intCast(@as(i64, @intCast(pc)) + i.bc()),
                    .throw => {
                        frame.pc = @intCast(pc);
                        return vm.throw(regs[i.a]);
                    },
                    .return_ => {},
                }
            },
            .resume_delegate => if (frame.resume_mode != .return_) {
                pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
            },
            .generator_return => {
                if (single) unreachable;
                frame.pc = @intCast(pc);
                frame.generator.?.return_value = regs[i.a];
                vm.exception = .generator_return;
                return error.JsException;
            },
            .yield_star_result => {
                frame.pc = @intCast(pc);
                const mode = regs[i.a].asInt();
                const result = regs[i.a + 1];
                var value = result;
                if (mode != 3) {
                    if (!result.isObject()) return vm.throwType("Iterator result is not an object", .{});
                    if (mode == 4) return vm.throwType("The iterator does not provide a 'throw' method", .{});
                    const done = (try vm.get(result, vm.name(.done))).truthy();
                    value = try vm.get(result, vm.name(.value));
                    regs[i.a + 1] = value;
                    if (!done) continue;
                }
                if (mode >= 2) {
                    frame.generator.?.return_value = value;
                    vm.exception = .generator_return;
                    return error.JsException;
                }
                pc = @intCast(@as(i64, @intCast(pc)) + i.bc());
            },
            .yield_star => {
                if (single) unreachable;
                frame.pc = @intCast(pc);
                if (i.x == 1) {
                    const mode = frame.resume_mode;
                    frame.resume_mode = .next;
                    const base = regs[i.b..];
                    regs[i.c] = .int(@backingInt(mode));
                    const method = switch (mode) {
                        .next => base[1],
                        .throw => (try vm.getMethod(base[0], vm.name(.throw))) orelse .undefined,
                        .return_ => (try vm.getMethod(base[0], vm.name(.@"return"))) orelse .undefined,
                    };
                    if (method != .undefined) {
                        regs[i.a] = try vm.call(method, base[0], &.{regs[i.a]});
                    } else if (mode == .return_) regs[i.c] = .int(3) else {
                        regs[i.c] = .int(4);
                        const f = try vm.getMethod(base[0], vm.name(.@"return")) orelse return vm.throwType("The iterator does not provide a 'throw' method", .{});
                        regs[i.a] = try vm.call(f, base[0], &.{});
                    }
                    i = fetch(single, instructions, pc);
                    pc += 1;
                    continue :sw i.op;
                }
                const g = frame.generator.?;
                const mode = frame.resume_mode;
                frame.resume_mode = .next;
                const base = regs[i.b..];
                const received = regs[i.a];
                var result: Value = undefined;
                if (base[1].isInt()) {
                    if (mode == .throw) return vm.throw(received);
                    if (mode == .return_) {
                        g.return_value = received;
                        vm.exception = .generator_return;
                        return error.JsException;
                    }
                    const v = try iteratorStep(vm, base) orelse {
                        regs[i.a] = .undefined;
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    };
                    result = try vm.iterResult(v, false);
                } else {
                    switch (mode) {
                        .next => result = try vm.call(base[1], base[0], &.{received}),
                        .throw => {
                            const f = try vm.getMethod(base[0], vm.name(.throw)) orelse {
                                if (try vm.getMethod(base[0], vm.name(.@"return"))) |r| _ = try vm.call(r, base[0], &.{});
                                return vm.throwType("The iterator does not provide a 'throw' method", .{});
                            };
                            result = try vm.call(f, base[0], &.{received});
                        },
                        .return_ => {
                            const f = try vm.getMethod(base[0], vm.name(.@"return")) orelse {
                                g.return_value = received;
                                vm.exception = .generator_return;
                                return error.JsException;
                            };
                            result = try vm.call(f, base[0], &.{received});
                        },
                    }
                    if (!result.isObject()) return vm.throwType("Iterator result is not an object", .{});
                    if ((try vm.get(result, vm.name(.done))).truthy()) {
                        const v = try vm.get(result, vm.name(.value));
                        if (mode == .return_) {
                            g.return_value = v;
                            vm.exception = .generator_return;
                            return error.JsException;
                        }
                        regs[i.a] = v;
                        i = fetch(single, instructions, pc);
                        pc += 1;
                        continue :sw i.op;
                    }
                }
                frame.pc = @intCast(pc - 1);
                generator.suspendFrame(vm, frame, .delegate, i.a);
                return result;
            },
            .close_upvalues => if (frame.upvalues != null) Vm.closeUpvalues(frame, i.a),
            .require_object => if (regs[i.a].isNullish()) {
                frame.pc = @intCast(pc);
                return vm.throwType("Cannot destructure '{s}' as it is {s}.", .{ @tagName(regs[i.a].typeOf()), @tagName(regs[i.a].typeOf()) });
            },
            .with_has => {
                frame.pc = @intCast(pc);
                const o = regs[i.b].asObject();
                var found = try vm.hasProperty(o, regs[i.c]);
                if (found) {
                    const blocked = try vm.get(regs[i.b], vm.wellKnown(.unscopables));
                    if (blocked.isObject() and (try vm.get(blocked, regs[i.c])).truthy()) found = false;
                }
                regs[i.a] = .boolean(found);
            },
            .to_object => {
                frame.pc = @intCast(pc);
                regs[i.a] = .object(try vm.toObject(regs[i.b]));
            },
            .import_call => {
                frame.pc = @intCast(pc);
                regs[i.a] = try importCall(vm, frame.closure, regs[i.b]);
            },
            .import_meta => regs[i.a] = if (vm.host.import_meta) |f| try f(vm.host.context.?, vm, frame.closure.module.?) else .undefined,
            .get_upvalue_checked, .set_upvalue_checked, .init_upvalue => unreachable,
        }
    }
}

pub const call_heat = 8;

pub inline fn beginCall(vm: *Vm, frame: *Vm.Frame, i: Instruction) Error!bool {
    const regs = frame.registers;
    var callee = regs[i.b];
    var this = regs[i.b + 1];
    var args = regs[i.b + 2 ..][0..i.c];
    if (callee.isObject()) {
        var o = callee.asObject();
        if (o.class == .native_function and Vm.isCallable(this)) {
            const native = o.cell(function.Native).function;
            if (native == &object_builtins.call and args.len > 0) {
                callee = this;
                o = callee.asObject();
                this = args[0];
                args = args[1..];
            } else if (native == &object_builtins.apply and args.len > 0 and args.len <= 2) {
                if (try applyFrame(vm, this.asObject(), args[0], if (args.len > 1) args[1] else .undefined)) {
                    vm.frames[vm.depth - 1].destination = i.a;
                    return true;
                }
            }
        }
        if (o.class == .bound_function) {
            const b = o.cell(function.Bound);
            if (try spreadFrame(vm, b.target, b.this, b.args, args)) {
                vm.frames[vm.depth - 1].destination = i.a;
                return true;
            }
        }
        if (o.class == .function and o.cell(Closure).code.isPlain()) {
            try vm.pushFrame(o, this, .undefined, args, false);
            vm.frames[vm.depth - 1].destination = i.a;
            return true;
        }
    }
    if (!Vm.isCallable(callee)) return throwNotCallable(vm, frame.code, frame.pc - 1, callee);
    regs[i.a] = try vm.call(callee, this, args);
    return false;
}

pub inline fn beginConstruct(vm: *Vm, frame: *Vm.Frame, i: Instruction) Error!bool {
    const regs = frame.registers;
    const callee = regs[i.b];
    if (!Vm.isConstructor(callee)) return throwNotConstructor(vm, frame.code, frame.pc - 1, callee);
    const args = if (i.op == .construct) regs[i.b + 2 ..][0..i.c] else try denseArguments(vm, regs[i.b + 2]);
    const o = callee.asObject();
    if (o.class == .function and !o.cell(Closure).code.is_derived) {
        const this = try vm.newObjectWith(try vm.prototypeFor(callee, .object_prototype), .object);
        try vm.pushFrame(o, .object(this), callee, args, false);
        const next = &vm.frames[vm.depth - 1];
        next.destination = i.a;
        next.is_construct = true;
        return true;
    }
    regs[i.a] = try vm.construct(callee, args, callee);
    return false;
}

fn applyFrame(vm: *Vm, f: *Object, this: Value, list: Value) Error!bool {
    if (f.class != .function) return false;
    var items: []const Value = &.{};
    if (list.isObject()) {
        const o = list.asObject();
        const length = switch (o.class) {
            .array => o.length,
            .arguments => blk: {
                const e = o.shape.find(vm.name(.length)) orelse return false;
                const v = o.slot(e.slot).*;
                break :blk if (!e.flags.accessor and v.isInt() and v.asInt() >= 0) @as(u32, @intCast(v.asInt())) else return false;
            },
            else => return false,
        };
        if (length != o.element_count or length > 256) return false;
        items = o.items();
        for (items) |v| if (v == .empty) return false;
    } else if (!list.isNullish()) return false;
    return try spreadFrame(vm, f, this, &.{}, items);
}

/// Starts a function whose arguments are not next to each other, unless that takes more than a frame.
fn spreadFrame(vm: *Vm, f: *Object, this: Value, first: []const Value, rest: []const Value) Error!bool {
    if (f.class != .function or !f.cell(Closure).code.isPlain()) return false;
    const top = vm.stack_top;
    const count = first.len + rest.len;
    if (top + count > vm.stack.len) return false;
    const args = vm.stack[top..][0..count];
    @memcpy(args[0..first.len], first);
    @memcpy(args[first.len..], rest);
    vm.stack_top += count;
    errdefer vm.stack_top = top;
    try vm.pushFrame(f, this, .undefined, args, false);
    vm.frames[vm.depth - 1].previous_top = top;
    return true;
}

fn throwUninitialized(vm: *Vm, name: Value) Error {
    const text = try vm.utf8(vm.gpa, name);
    defer vm.gpa.free(text);
    if (std.mem.eql(u8, text, "this")) return vm.throwError(.reference_error, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
    return vm.throwError(.reference_error, "Cannot access '{s}' before initialization", .{text});
}

fn calleeText(code: *const Code, at: u32) []const u8 {
    const text = code.source.text;
    const start = @min(code.positions[at], text.len);
    var end = start;
    var depth: usize = 0;
    while (end < text.len and end - start < 80) : (end += 1) switch (text[end]) {
        '(' => if (depth == 0 and end > start) break else {
            depth += 1;
        },
        ')' => if (depth == 0) break else {
            depth -= 1;
        },
        '\n', ';', ',' => if (depth == 0) break,
        else => {},
    };
    while (end < text.len and end > start and text[end] & 0xC0 == 0x80) end -= 1;
    return std.mem.trim(u8, text[start..end], " \t\r\n");
}

fn throwNotCallable(vm: *Vm, code: *const Code, at: u32, callee: Value) Error {
    _ = callee;
    return vm.throwType("{s} is not a function", .{calleeText(code, at)});
}

fn throwNotConstructor(vm: *Vm, code: *const Code, at: u32, callee: Value) Error {
    _ = callee;
    const text = calleeText(code, at);
    return vm.throwType("{s} is not a constructor", .{std.mem.trimStart(u8, if (std.mem.startsWith(u8, text, "new")) text[3..] else text, " ")});
}

fn getGlobal(vm: *Vm, cache: *bytecode.Cache, quiet: bool) Error!Value {
    const r = vm.realm;
    if (r.lexicals.shape.find(cache.key)) |e| {
        const v = r.lexicals.slot(e.slot).*;
        if (v == .empty) return throwUninitialized(vm, cache.key);
        cache.holder = r.lexicals;
        cache.epoch = r.global_epoch;
        cache.shape = r.lexicals.shape;
        cache.slot = e.slot;
        return v;
    }
    if (r.global.class != .proxy) if (r.global.shape.find(cache.key)) |e| if (!e.flags.accessor) {
        cache.holder = r.global;
        cache.epoch = r.global_epoch;
        cache.shape = r.global.shape;
        cache.slot = e.slot;
        return r.global.slot(e.slot).*;
    };
    if (!try vm.hasProperty(r.global, cache.key)) {
        if (quiet) return .undefined;
        const text = try vm.describeKey(cache.key);
        defer vm.gpa.free(text);
        return vm.throwError(.reference_error, "{s} is not defined", .{text});
    }
    return try vm.getFrom(r.global, cache.key, r.this);
}

fn setGlobal(vm: *Vm, cache: *bytecode.Cache, value: Value, strict: bool) Error!void {
    const r = vm.realm;
    const key = cache.key;
    if (r.lexicals.shape.find(key)) |e| {
        const slot = r.lexicals.slot(e.slot);
        if (slot.* == .empty) return throwUninitialized(vm, key);
        if (!e.flags.writable) return vm.throwType("Assignment to constant variable.", .{});
        slot.* = value;
        cache.* = .{ .key = key, .holder = r.lexicals, .shape = r.lexicals.shape, .slot = e.slot, .epoch = r.global_epoch };
        return;
    }
    if (r.global.class == .object) if (r.global.shape.find(key)) |e| if (e.flags.writable and !e.flags.accessor) {
        r.global.slot(e.slot).* = value;
        cache.* = .{ .key = key, .holder = r.global, .shape = r.global.shape, .slot = e.slot, .epoch = r.global_epoch };
        return;
    };
    if (strict and !try vm.hasProperty(r.global, key)) {
        const text = try vm.describeKey(key);
        defer vm.gpa.free(text);
        return vm.throwError(.reference_error, "{s} is not defined", .{text});
    }
    return try vm.setProperty(.object(r.global), key, value, strict);
}

fn declareGlobal(vm: *Vm, key: Value, kind: u8, value: Value) Error!void {
    const r = vm.realm;
    const lexical = r.lexicals.shape.find(key) != null;
    if (lexical) {
        const text = try vm.describeKey(key);
        defer vm.gpa.free(text);
        return vm.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{text});
    }
    switch (kind) {
        0 => if (!try vm.hasOwn(r.global, key)) try vm.define(r.global, key, .undefined, .{ .writable = true, .enumerable = true }),
        1, 2 => {
            r.global_epoch = vm.nextGlobalEpoch();
            try r.lexicals.addProperty(&vm.heap, key, .empty, .{ .writable = kind == 1, .enumerable = true });
        },
        else => if (!try vm.defineOwn(r.global, key, .data(value, .{ .writable = true, .enumerable = true }))) try vm.setProperty(.object(r.global), key, value, true),
    }
}

pub fn defineField(vm: *Vm, frame: *Vm.Frame, i: Instruction) Error!void {
    const o = frame.registers[i.a].asObject();
    const value = frame.registers[i.b];
    const cache = &frame.code.caches[i.cacheIndex()];
    if (o.shape == cache.shape) {
        try o.reserveSlots(&vm.heap, cache.slot + 1);
        o.shape = cache.next_shape.?;
        o.slot(cache.slot).* = value;
        return;
    }
    if (cache.key.isString() and !o.shape.dictionary and o.shape.find(cache.key) == null) {
        const before = o.shape;
        try o.addProperty(&vm.heap, cache.key, value, .data);
        if (!o.shape.dictionary) {
            cache.shape = before;
            cache.next_shape = o.shape;
            cache.slot = before.slot_count;
        }
        return;
    }
    return vm.define(o, cache.key, value, .data);
}

pub fn setIndex(vm: *Vm, frame: *Vm.Frame, i: Instruction) Error!void {
    const base = frame.registers[i.a];
    const key = frame.registers[i.b];
    const value = frame.registers[i.c];
    if (base.isObject()) {
        const o = base.asObject();
        if (key.isInt()) {
            const n: u32 = @bitCast(key.asInt());
            if (o.class == .array and n == o.element_count and n == o.length and vm.hasFastIteration(o) and o.extensible and o.length_writable) return o.setElement(&vm.heap, n, value);
        } else if (key.isString()) if (vm.knownSlot(o, key.asString())) |slot| {
            slot.* = value;
            return;
        };
    }
    if (base.isNullish()) return vm.throwType("Cannot set properties of {s}", .{if (base == .null) "null" else "undefined"});
    const name = try vm.toKey(key);
    if (base.isObject() and !name.isInt()) {
        const o = base.asObject();
        if ((o.class == .object or o.class == .function) and o.extensible and vm.knownAbsent(o, name)) return o.addProperty(&vm.heap, name, value, .data);
    }
    return vm.setProperty(base, name, value, frame.code.strict);
}

pub fn getIndex(vm: *Vm, base: Value, key: Value) Error!Value {
    if (base.isString() and key.isInt() and key.asInt() >= 0 and key.asInt() < base.asString().len) return try vm.characterAt(base.asString(), @intCast(key.asInt()));
    if (base.isNullish()) {
        const text = if (key.isObject()) try vm.gpa.dupe(u8, "[object]") else try vm.describeKey(key);
        defer vm.gpa.free(text);
        return vm.throwType("Cannot read properties of {s} (reading '{s}')", .{ if (base == .null) "null" else "undefined", text });
    }
    return try vm.get(base, try vm.toKey(key));
}

pub fn add(vm: *Vm, a: Value, b: Value) Error!Value {
    if (a.isString() and b.isString()) return .string(try vm.concat(a.asString(), b.asString()));
    const x = try vm.toPrimitive(a, .default);
    const y = try vm.toPrimitive(b, .default);
    if (x.isString() or y.isString()) {
        const s = try vm.toString(x);
        return .string(try vm.concat(s, try vm.toString(y)));
    }
    if (x.isNumber() and y.isNumber()) return .number(x.asNumber() + y.asNumber());
    return arithmetic(vm, .add, x, y);
}

pub fn remainder(x: f64, y: f64) f64 {
    if (std.math.isInf(y) and !std.math.isInf(x) and x == x) return x;
    if (y == 0 or std.math.isInf(x) or x != x or y != y) return std.math.nan(f64);
    const r = @rem(@abs(x), @abs(y));
    return if (std.math.signbit(x)) -r else r;
}

pub fn power(x: f64, y: f64) f64 {
    if (y != y) return y;
    if (y == 0) return 1;
    if (std.math.isInf(y) and @abs(x) == 1) return std.math.nan(f64);
    if (y == 0.5 and !std.math.isInf(x)) return if (x == 0) 0 else @sqrt(x);
    return std.math.pow(f64, x, y);
}

pub fn arithmetic(vm: *Vm, op: BigInt.Op, a: Value, b: Value) Error!Value {
    const x = try vm.toNumeric(a);
    const y = try vm.toNumeric(b);
    if (x.isBigInt() or y.isBigInt()) {
        if (!x.isBigInt() or !y.isBigInt()) return vm.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
        return .bigint(BigInt.apply(&vm.heap, op, x.asBigInt(), y.asBigInt()) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.DivisionByZero => vm.throwRange("Division by zero", .{}),
            error.NegativeExponent => vm.throwRange("Exponent must be non-negative", .{}),
            error.TooBig => vm.throwRange("Maximum BigInt size exceeded", .{}),
        });
    }
    const p = x.asNumber();
    const q = y.asNumber();
    return .number(switch (op) {
        .add => p + q,
        .sub => p - q,
        .mul => p * q,
        .div => p / q,
        .mod => remainder(p, q),
        .exp => power(p, q),
        else => unreachable,
    });
}

fn bitwise(comptime op: bytecode.Op, x: i32, y: i32) Value {
    const n: u5 = @truncate(@as(u32, @bitCast(y)));
    return switch (op) {
        .bit_and => .int(x & y),
        .bit_or => .int(x | y),
        .bit_xor => .int(x ^ y),
        .shl => .int(@bitCast(@as(u32, @bitCast(x)) << n)),
        .shr => .int(x >> n),
        .ushr => .from(@as(u32, @bitCast(x)) >> n),
        else => comptime unreachable,
    };
}

fn bitwiseSlow(vm: *Vm, comptime op: bytecode.Op, a: Value, b: Value) Error!Value {
    const x = try vm.toNumeric(a);
    const y = try vm.toNumeric(b);
    if (x.isBigInt() or y.isBigInt()) {
        if (op == .ushr) return vm.throwType("BigInts have no unsigned right shift, use >> instead", .{});
        return arithmetic(vm, @field(BigInt.Op, @tagName(if (op == .ushr) .shr else op)), x, y);
    }
    return bitwise(op, number.toInt32(x.asNumber()), number.toInt32(y.asNumber()));
}

inline fn relation(vm: *Vm, frame: *Vm.Frame, pc: usize, comptime op: bytecode.Op, a: Value, b: Value) Error!bool {
    if (a.isInt() and b.isInt()) return switch (op) {
        .lt => a.asInt() < b.asInt(),
        .le => a.asInt() <= b.asInt(),
        .gt => a.asInt() > b.asInt(),
        .ge => a.asInt() >= b.asInt(),
        else => comptime unreachable,
    };
    if (a.isNumber() and b.isNumber()) return switch (op) {
        .lt => a.asNumber() < b.asNumber(),
        .le => a.asNumber() <= b.asNumber(),
        .gt => a.asNumber() > b.asNumber(),
        .ge => a.asNumber() >= b.asNumber(),
        else => comptime unreachable,
    };
    frame.pc = @intCast(pc);
    const order = try vm.compare(a, b, true) orelse return false;
    return switch (op) {
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
        else => comptime unreachable,
    };
}

fn denseArguments(vm: *Vm, v: Value) Error![]const Value {
    const o = v.asObject();
    if (o.length > 100_000) return vm.throwRange("Maximum call stack size exceeded", .{});
    for (o.items()) |*e| if (e.* == .empty) {
        e.* = .undefined;
    };
    return o.items();
}

pub fn copyProperties(vm: *Vm, target: *Object, source: Value, excluded: []const Value) Error!void {
    if (source.isNullish()) return;
    const from = try vm.toObject(source);
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    if (excluded.len == 0 and try from.copyInto(&vm.heap, target)) return;
    try vm.ownKeys(from, &keys);
    outer: for (keys.items) |key| {
        for (excluded) |e| if (e == key) continue :outer;
        const p = try vm.getOwn(from, key) orelse continue;
        if (!p.flags.enumerable) continue;
        const v = if (p.flags.accessor or from.class == .proxy) try vm.getFrom(from, key, .object(from)) else p.value;
        try vm.createData(target, key, v);
    }
}

pub fn setName(vm: *Vm, f: *Object, key: Value, prefix: u8) Error!void {
    var s: *String = if (key.isSymbol()) blk: {
        const d = key.asSymbol().description orelse break :blk vm.name(.empty).asString();
        if (key.asSymbol().private) break :blk d;
        const open = try vm.concat(try .fromLatin1(&vm.heap, "["), d);
        break :blk try vm.concat(open, try .fromLatin1(&vm.heap, "]"));
    } else try vm.toString(key);
    if (prefix != 0) s = try vm.concat(try .fromLatin1(&vm.heap, if (prefix == 1) "get " else "set "), s);
    const e = f.shape.find(vm.name(.name)) orelse return;
    if (f.class == .function and f.cell(Closure).code.is_class_constructor and e.flags.accessor) return;
    if (!e.flags.accessor and f.slot(e.slot).isString() and (f.slot(e.slot).asString().len == 0 or prefix != 0)) f.slot(e.slot).* = .string(s);
}

fn defineClass(vm: *Vm, frame: *Vm.Frame, code: *Code, out: [*]Value, parent: Value) Error!void {
    var prototype_parent: ?*Object = vm.realm.get(.object_prototype);
    var constructor_parent: *Object = vm.realm.get(.function_prototype);
    if (parent != .empty) {
        if (parent == .null) prototype_parent = null else {
            if (!Vm.isConstructor(parent)) {
                const text = if (parent.isObject()) try vm.gpa.dupe(u8, "#<Object>") else try vm.utf8(vm.gpa, parent);
                defer vm.gpa.free(text);
                return vm.throwType("Class extends value {s} is not a constructor or null", .{text});
            }
            const p = try vm.get(parent, vm.name(.prototype));
            if (!p.isObject() and p != .null) return vm.throwType("Class extends value does not have valid prototype property", .{});
            prototype_parent = p.toObjectOrNull();
            constructor_parent = parent.asObject();
        }
    }
    const p = try vm.newObjectWith(prototype_parent, .object);
    out[1] = .object(p);
    const f = try vm.newClosure(code, frame);
    out[0] = .object(f);
    f.cell(Closure).home = p;
    if (constructor_parent != f.shape.prototype) try f.setPrototypeRaw(&vm.heap, constructor_parent);
    try f.addProperty(&vm.heap, vm.name(.prototype), .object(p), .constant);
    try p.addProperty(&vm.heap, vm.name(.constructor), .object(f), .method);
}

fn templateObject(vm: *Vm, t: *bytecode.TemplateLiteral) Error!*Object {
    if (t.object) |o| if (t.realm == vm.realm.id) return o;
    const o = try vm.newArray(t.cooked);
    const raw = try vm.newArray(t.raw);
    try vm.define(o, vm.name(.raw), .object(raw), .constant);
    try freeze(vm, raw);
    try freeze(vm, o);
    t.object = o;
    t.realm = vm.realm.id;
    return o;
}

pub fn freeze(vm: *Vm, o: *Object) Error!void {
    if (!try vm.preventExtensions(o)) return vm.throwType("Cannot prevent extensions", .{});
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.ownKeys(o, &keys);
    for (keys.items) |key| {
        const p = try vm.getOwn(o, key) orelse continue;
        const d: Vm.Descriptor = if (p.flags.accessor) .{ .configurable = false } else .{ .configurable = false, .writable = false };
        if (!try vm.defineOwn(o, key, d)) return vm.throwKey("Cannot redefine property: {s}", key);
    }
}

pub fn createArguments(vm: *Vm, frame: *Vm.Frame) Error!*Object {
    const o = try vm.newObjectFrom(.object_prototype, .arguments);
    if (frame.arguments.len > 0) {
        try o.reserveElements(&vm.heap, frame.arguments.len);
        @memcpy(o.elements[0..frame.arguments.len], frame.arguments);
        o.element_count = @intCast(frame.arguments.len);
    }
    try o.addProperty(&vm.heap, vm.name(.length), .from(frame.arguments.len), .method);
    try o.addProperty(&vm.heap, vm.wellKnown(.iterator), .object(vm.realm.get(.array_values)), .method);
    if (frame.code.strict) {
        const thrower = vm.realm.get(.throw_type_error);
        try vm.defineAccessor(o, vm.name(.callee), thrower, thrower, .constant);
    } else try o.addProperty(&vm.heap, vm.name(.callee), .object(frame.callee), .method);
    return o;
}

fn getIterator(vm: *Vm, out: [*]Value, source: Value, is_async: bool) Error!void {
    if (!is_async and source.isObject() and vm.hasFastIteration(source.asObject())) {
        out[0] = source;
        out[1] = .int(0);
        out[2] = .false;
        return;
    }
    if (is_async) {
        if (try vm.getMethod(source, vm.wellKnown(.asyncIterator))) |f| {
            const it = try vm.call(f, source, &.{});
            if (!it.isObject()) return vm.throwType("Result of the Symbol.asyncIterator method is not an object", .{});
            out[0] = it;
            out[1] = try vm.get(it, vm.name(.next));
            out[2] = .false;
            return;
        }
    }
    const f = if (source.isNullish()) null else try vm.getMethod(source, vm.wellKnown(.iterator));
    if (f == null) {
        if (source.isSymbol() or source.isObject()) return vm.throwType("object is not iterable (cannot read property Symbol(Symbol.iterator))", .{});
        const text = try vm.utf8(vm.gpa, source);
        defer vm.gpa.free(text);
        return vm.throwType("{s} is not iterable", .{text});
    }
    const it = try vm.call(f.?, source, &.{});
    if (!it.isObject()) return vm.throwType("Result of the Symbol.iterator method is not an object", .{});
    out[0] = it;
    out[1] = try vm.get(it, vm.name(.next));
    out[2] = .false;
    if (is_async) {
        const wrapper = try generator.asyncFromSync(vm, it, out[1]);
        out[0] = wrapper;
        out[1] = try vm.get(wrapper, vm.name(.next));
    }
}

fn iteratorStep(vm: *Vm, base: [*]Value) Error!?Value {
    if (base[2] == .true) return null;
    if (base[1].isInt()) {
        const o = base[0].asObject();
        const n: u32 = @intCast(base[1].asInt());
        if (n < o.length) {
            base[1] = .int(@intCast(n + 1));
            return if (n < o.element_count and o.elements[n] != .empty) o.elements[n] else try vm.get(base[0], .int(@intCast(n)));
        }
        base[2] = .true;
        return null;
    }
    base[2] = .true;
    const r = try vm.call(base[1], base[0], &.{});
    if (!r.isObject()) return vm.throwType("Iterator result is not an object", .{});
    if ((try vm.get(r, vm.name(.done))).truthy()) return null;
    const v = try vm.get(r, vm.name(.value));
    base[2] = .false;
    return v;
}

fn importCall(vm: *Vm, closure: *Closure, specifier: Value) Error!Value {
    const attempt = struct {
        fn f(v: *Vm, c: *Closure, s: Value) Error!Value {
            const text = try v.utf8(v.gpa, s);
            defer v.gpa.free(text);
            const import = v.host.import orelse return v.throwType("Dynamic import is not supported here", .{});
            return import(v.host.context.?, v, c, text);
        }
    }.f;
    return attempt(vm, closure, specifier) catch |err| {
        if (err != error.JsException) return err;
        const p = try promise.new(vm);
        try promise.reject(vm, p, vm.exception);
        return .object(p);
    };
}
