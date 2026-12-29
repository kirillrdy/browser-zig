const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Frame = Vm.Frame;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Object = object.Object;
const bytecode = @import("bytecode.zig");
const interpreter = @import("interpreter.zig");
const promise = @import("promise.zig");

pub const Generator = struct {
    frame: Frame,
    registers: []Value,
    state: enum { start, suspended, running, done } = .start,
    suspension: Suspension = .initial,
    destination: u16 = 0,
    kind: enum { generator, async, async_generator },
    promise: ?*Object = null,
    return_value: Value = .undefined,
    busy: bool = false,
    queue: std.ArrayList(Request) = .empty,

    pub const Suspension = enum { none, initial, yield, delegate, await };
    const Request = struct { mode: Frame.ResumeMode, value: Value, promise: *Object };

    pub fn trace(g: *Generator, h: *Heap) void {
        h.markAll(g.registers);
        h.countExternal(g.registers.len * 8);
        h.markCell(g.frame.code);
        h.markCell(g.frame.closure);
        h.markCell(g.frame.callee);
        h.mark(g.frame.this);
        h.mark(g.frame.new_target);
        h.markOptional(g.promise);
        h.mark(g.return_value);
        for (g.queue.items) |r| {
            h.mark(r.value);
            h.markCell(r.promise);
        }
        var u = g.frame.upvalues;
        while (u) |x| : (u = x.next) h.markCell(x);
    }

    pub fn finalize(g: *Generator, gpa: Allocator) void {
        gpa.free(g.registers);
        g.queue.deinit(gpa);
    }
};

pub fn create(vm: *Vm, callee: *Object, this: Value, args: []const Value) Error!*Generator {
    const closure = callee.cell(bytecode.Closure);
    const code = closure.code;
    const registers = try vm.gpa.alloc(Value, code.register_count);
    errdefer vm.gpa.free(registers);
    @memset(registers, .undefined);
    const n = @min(args.len, code.parameter_count);
    @memcpy(registers[0..n], args[0..n]);
    vm.heap.external(registers.len * 8);
    const g = try vm.heap.create(Generator);
    g.* = .{
        .registers = registers,
        .kind = if (!code.is_generator) .async else if (code.is_async) .async_generator else .generator,
        .frame = .{
            .code = code,
            .closure = closure,
            .callee = callee,
            .registers = registers.ptr,
            .is_entry = true,
            .this = this,
            .new_target = .undefined,
            .arguments = args,
            .generator = g,
            .previous_top = 0,
            .previous_realm = vm.realm,
            .upvalue_table = closure.upvalues().ptr,
        },
    };
    return g;
}

pub fn start(vm: *Vm, callee: *Object, this: Value, args: []const Value) Error!Value {
    const g = try create(vm, callee, this, args);
    const saved = vm.realm;
    vm.realm = g.frame.closure.realm;
    defer vm.realm = saved;
    if (g.kind == .async) {
        g.promise = try promise.new(vm);
        const p = g.promise.?;
        try stepAsync(vm, g, .next, .undefined);
        return .object(p);
    }
    _ = try continueFrame(vm, g, .next, .undefined);
    g.state = .start;
    const is_async = g.kind == .async_generator;
    const own = try vm.get(.object(callee), vm.name(.prototype));
    const prototype = own.toObjectOrNull() orelse vm.realm.get(if (is_async) .async_generator_prototype else .generator_prototype);
    return .object(try vm.newCellObject(prototype, if (is_async) .async_generator else .generator, g));
}

pub fn suspendFrame(vm: *Vm, frame: *Frame, suspension: Generator.Suspension, destination: u16) void {
    const g = frame.generator.?;
    g.frame = frame.*;
    g.frame.arguments = &.{};
    g.suspension = suspension;
    g.destination = destination;
    g.state = .suspended;
    vm.popFrame();
}

fn continueFrame(vm: *Vm, g: *Generator, mode: Frame.ResumeMode, value: Value) Error!Value {
    try vm.checkNative();
    try vm.poll();
    if (vm.heap.shouldCollect()) {
        const kept = vm.persistent.items.len;
        try vm.persistent.append(vm.gpa, value);
        try vm.persistent.append(vm.gpa, .cell(g));
        try vm.persistent.appendSlice(vm.gpa, g.frame.arguments);
        vm.collect();
        vm.persistent.shrinkRetainingCapacity(kept);
    }
    const suspension = g.suspension;
    g.state = .running;
    g.suspension = .none;
    vm.frames[vm.depth] = g.frame;
    const frame = &vm.frames[vm.depth];
    frame.previous_top = vm.stack_top;
    frame.previous_realm = vm.realm;
    vm.depth += 1;
    vm.realm = frame.closure.realm;
    var pending: ?Value = null;
    switch (suspension) {
        .initial, .none => switch (mode) {
            .next => {},
            .throw => pending = value,
            .return_ => pending = .generator_return,
        },
        .delegate => {
            frame.resume_mode = mode;
            frame.registers[g.destination] = value;
        },
        .yield, .await => switch (mode) {
            .next => frame.registers[g.destination] = value,
            .throw => pending = value,
            .return_ => pending = .generator_return,
        },
    }
    if (pending) |p| if (p == .generator_return) {
        g.return_value = value;
    };
    const result = interpreter.run(vm, pending) catch |err| {
        g.state = .done;
        if (err == error.JsException and vm.exception == .generator_return) return g.return_value;
        return err;
    };
    if (g.suspension == .none) g.state = .done;
    return result;
}

pub fn resumeGenerator(vm: *Vm, g: *Generator, mode: Frame.ResumeMode, value: Value) Error!Value {
    if (g.state == .running) return vm.throwType("Generator is already running", .{});
    if (g.state == .start and mode != .next) g.state = .done;
    if (g.state == .done) return switch (mode) {
        .next => vm.iterResult(.undefined, true),
        .throw => vm.throw(value),
        .return_ => vm.iterResult(value, true),
    };
    const v = try continueFrame(vm, g, mode, value);
    if (g.state == .done) return try vm.iterResult(v, true);
    if (g.suspension == .delegate) return v;
    return try vm.iterResult(v, false);
}

pub fn stepAsync(vm: *Vm, g: *Generator, mode: Frame.ResumeMode, value: Value) Error!void {
    const v = continueFrame(vm, g, mode, value) catch |err| {
        if (err != error.JsException) return err;
        return promise.reject(vm, g.promise.?, vm.exception);
    };
    if (g.state == .done) return promise.resolve(vm, g.promise.?, v);
    return awaitValue(vm, g, v);
}

fn awaitValue(vm: *Vm, g: *Generator, v: Value) Error!void {
    const p = promise.coerce(vm, v) catch |err| {
        if (err != error.JsException) return err;
        const rejected = try promise.new(vm);
        try promise.reject(vm, rejected, vm.exception);
        return promise.react(vm, rejected, .{ .generator = g });
    };
    return promise.react(vm, p, .{ .generator = g });
}

pub fn continueAfterAwait(vm: *Vm, g: *Generator, mode: Frame.ResumeMode, value: Value) Error!void {
    const saved = vm.realm;
    vm.realm = g.frame.closure.realm;
    defer vm.realm = saved;
    if (g.kind == .async) return stepAsync(vm, g, mode, value);
    if (g.state == .done) {
        const r = g.queue.orderedRemove(0);
        g.busy = false;
        if (mode == .throw) try promise.reject(vm, r.promise, value) else try promise.resolve(vm, r.promise, try vm.iterResult(value, true));
        return drain(vm, g);
    }
    try stepAsyncGenerator(vm, g, mode, value);
    return drain(vm, g);
}

fn stepAsyncGenerator(vm: *Vm, g: *Generator, mode: Frame.ResumeMode, value: Value) Error!void {
    g.busy = true;
    const v = continueFrame(vm, g, mode, value) catch |err| {
        if (err != error.JsException) return err;
        const reason = vm.exception;
        g.busy = false;
        return promise.reject(vm, g.queue.orderedRemove(0).promise, reason);
    };
    if (g.state != .done and g.suspension == .await) return awaitValue(vm, g, v);
    g.busy = false;
    const r = g.queue.orderedRemove(0);
    try promise.resolve(vm, r.promise, try vm.iterResult(v, g.state == .done));
}

fn drain(vm: *Vm, g: *Generator) Error!void {
    while (g.queue.items.len > 0 and !g.busy) {
        const r = g.queue.items[0];
        if (g.state == .start and r.mode != .next) g.state = .done;
        if (g.state != .done) {
            try stepAsyncGenerator(vm, g, r.mode, r.value);
            continue;
        }
        switch (r.mode) {
            .next => {
                _ = g.queue.orderedRemove(0);
                try promise.resolve(vm, r.promise, try vm.iterResult(.undefined, true));
            },
            .throw => {
                _ = g.queue.orderedRemove(0);
                try promise.reject(vm, r.promise, r.value);
            },
            .return_ => {
                g.busy = true;
                try awaitValue(vm, g, r.value);
            },
        }
    }
}

fn generatorMethod(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .generator) return vm.throwType("next method called on incompatible receiver", .{});
    return resumeGenerator(vm, c.this.asObject().cell(Generator), @fromBackingInt(@intCast(c.native().magic)), c.arg(0));
}

fn asyncGeneratorMethod(vm: *Vm, c: *const Call) Error!Value {
    const p = try promise.new(vm);
    if (!c.this.isObject() or c.this.asObject().class != .async_generator) {
        try promise.reject(vm, p, .object(try vm.newError(.type_error, "next method called on incompatible receiver")));
        return .object(p);
    }
    const g = c.this.asObject().cell(Generator);
    try g.queue.append(vm.gpa, .{ .mode = @fromBackingInt(@intCast(c.native().magic)), .value = c.arg(0), .promise = p });
    if (!g.busy) try drain(vm, g);
    return .object(p);
}

pub fn install(vm: *Vm) Error!void {
    for ([_]Vm.Name{ .next, .throw, .@"return" }, 0..) |n, i| {
        for ([_]@import("Realm.zig").Intrinsic{ .generator_prototype, .async_generator_prototype }) |which| {
            const f = try vm.newNative(vm.name(n), if (which == .generator_prototype) generatorMethod else asyncGeneratorMethod, .{ .length = 1, .magic = @intCast(i) });
            try vm.define(vm.realm.get(which), vm.name(n), .object(f), .method);
        }
    }
}

fn asyncFromSyncMethod(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    const it = n.captures[0];
    const p = try promise.new(vm);
    const attempt = struct {
        fn f(v: *Vm, call: *const Call, iterator: Value, out: *Object) Error!void {
            const native = call.native();
            const method = switch (native.magic) {
                0 => native.captures[1],
                1 => try v.getMethod(iterator, v.name(.throw)) orelse {
                    if (try v.getMethod(iterator, v.name(.@"return"))) |close| {
                        const r = try v.call(close, iterator, &.{});
                        if (!r.isObject()) return v.throwType("Iterator result is not an object", .{});
                    }
                    return v.throwType("The iterator does not provide a 'throw' method", .{});
                },
                else => try v.getMethod(iterator, v.name(.@"return")) orelse return promise.resolve(v, out, try v.iterResult(call.arg(0), true)),
            };
            const r = try v.call(method, iterator, call.args);
            if (!r.isObject()) return v.throwType("Iterator result is not an object", .{});
            const done = (try v.get(r, v.name(.done))).truthy();
            const closes = !done and native.magic != 2;
            const inner = try v.get(r, v.name(.value));
            const value = promise.coerce(v, inner) catch |err| {
                if (err == error.JsException and closes) closeQuietly(v, iterator);
                return err;
            };
            const unwrap = try v.newNative(v.name(.empty), unwrapResult, .{ .length = 1, .magic = @intFromBool(done) });
            const failed: Value = if (closes) .object(try v.newNative(v.name(.empty), closeAndThrow, .{ .length = 1, .captures = .{ iterator, .undefined, .undefined } })) else .undefined;
            _ = try promise.then(v, value, .object(unwrap), failed, .{ .promise = .object(out) });
        }
    }.f;
    attempt(vm, c, it, p) catch |err| {
        if (err != error.JsException) return err;
        try promise.reject(vm, p, vm.exception);
    };
    return .object(p);
}

fn closeQuietly(vm: *Vm, iterator: Value) void {
    const kept = vm.exception;
    defer vm.exception = kept;
    const f = vm.getMethod(iterator, vm.name(.@"return")) catch return orelse return;
    _ = vm.call(f, iterator, &.{}) catch {};
}

fn closeAndThrow(vm: *Vm, c: *const Call) Error!Value {
    closeQuietly(vm, c.native().captures[0]);
    return vm.throw(c.arg(0));
}

fn unwrapResult(vm: *Vm, c: *const Call) Error!Value {
    return try vm.iterResult(c.arg(0), c.native().magic == 1);
}

pub fn asyncFromSync(vm: *Vm, iterator: Value, next: Value) Error!Value {
    const o = try vm.newObjectFrom(.async_iterator_prototype, .object);
    for ([_]Vm.Name{ .next, .throw, .@"return" }, 0..) |n, i| {
        const f = try vm.newNative(vm.name(n), asyncFromSyncMethod, .{ .length = 1, .magic = @intCast(i), .captures = .{ iterator, next, .undefined } });
        try vm.define(o, vm.name(n), .object(f), .method);
    }
    return .object(o);
}

pub const ForIn = struct {
    object: ?*Object,
    keys: std.ArrayList(Value) = .empty,
    index: usize = 0,
    own: usize = 0,
    shape: ?*object.Shape = null,
    uses_shape: bool = false,

    pub const lazy_finalize = true;

    pub fn trace(f: *ForIn, h: *Heap) void {
        h.markOptional(f.shape);
        h.markOptional(f.object);
        h.markAll(f.keys.items);
    }

    pub fn finalize(f: *ForIn, gpa: Allocator) void {
        f.keys.deinit(gpa);
    }

    pub fn start(vm: *Vm, v: Value) Error!Value {
        const f = try vm.heap.create(ForIn);
        f.* = .{ .object = null };
        if (v.isNullish()) return .cell(f);
        const o = try vm.toObject(v);
        f.object = o;
        if (try f.startPlain(vm, o)) return .cell(f);
        var seen: std.HashMapUnmanaged(Value, void, Value.HashContext, 80) = .empty;
        defer seen.deinit(vm.gpa);
        var keys: std.ArrayList(Value) = .empty;
        defer keys.deinit(vm.gpa);
        var it: ?*Object = o;
        while (it) |x| : (it = try vm.getPrototypeOf(x)) {
            if (x != o and x.class != .proxy and x.element_count == 0 and x.class != .host) {
                const any = for (x.shape.entries()) |e| {
                    if (e.flags.enumerable and e.key.isString()) break true;
                } else false;
                if (!any and x.shape.prototype == null) break;
            }
            keys.clearRetainingCapacity();
            try vm.ownKeys(x, &keys);
            for (keys.items) |key| {
                if (key.isSymbol()) continue;
                const p = try vm.getOwn(x, key) orelse continue;
                if ((try seen.getOrPut(vm.gpa, key)).found_existing) continue;
                if (p.flags.enumerable) {
                    if (f.keys.capacity == 0) vm.heap.registerFinalizer(f);
                    try f.keys.append(vm.gpa, key);
                }
            }
        }
        return .cell(f);
    }

    fn isPlain(o: *const Object) bool {
        return switch (o.class) {
            .proxy, .host, .string, .typed_array, .module_namespace => false,
            else => true,
        };
    }

    fn startPlain(f: *ForIn, vm: *Vm, o: *Object) Error!bool {
        if (!isPlain(o) or o.shape.dictionary) return false;
        var it = o.shape.prototype;
        while (it) |p| : (it = p.shape.prototype) {
            if (!isPlain(p) or p.element_count > 0) return false;
            for (p.shape.entries()) |e| if (e.flags.enumerable and !e.key.isSymbol() and e.key != .empty) return false;
        }
        if (o.element_count == 0) {
            f.own = o.shape.count;
            f.shape = o.shape;
            f.uses_shape = true;
            return true;
        }
        const cap = @as(usize, o.element_count) + o.shape.count;
        if (cap > 0) {
            vm.heap.registerFinalizer(f);
            try f.keys.ensureTotalCapacityPrecise(vm.gpa, cap);
            for (o.items(), 0..) |v, i| if (v != .empty) f.keys.appendAssumeCapacity(.int(@intCast(i)));
            for (o.shape.entries()) |e| if (e.flags.enumerable and e.key.isString()) f.keys.appendAssumeCapacity(e.key);
        }
        f.own = f.keys.items.len;
        f.shape = o.shape;
        return true;
    }

    pub fn nextOwn(f: *ForIn) ?Value {
        if (f.uses_shape) {
            const o = f.object orelse return null;
            if (o.shape != f.shape) return null;
            const entries = o.shape.entries();
            while (f.index < f.own) {
                const e = entries[f.index];
                f.index += 1;
                if (e.flags.enumerable and e.key.isString()) return e.key;
            }
            return null;
        }
        if (f.index >= f.own or f.object.?.shape != f.shape) return null;
        const key = f.keys.items[f.index];
        if (!key.isString()) return null;
        f.index += 1;
        return key;
    }

    pub fn next(f: *ForIn, vm: *Vm) Error!?Value {
        if (f.uses_shape) {
            const entries = f.shape.?.entries();
            while (f.index < f.own) {
                const e = entries[f.index];
                f.index += 1;
                if (!e.flags.enumerable or !e.key.isString()) continue;
                if (!try vm.hasProperty(f.object.?, e.key)) continue;
                return e.key;
            }
            return null;
        }
        while (f.index < f.keys.items.len) {
            const key = f.keys.items[f.index];
            f.index += 1;
            if (!try vm.hasProperty(f.object.?, key)) continue;
            return try vm.keyToValue(key);
        }
        return null;
    }
};

pub fn hoistModule(vm: *Vm, g: *Generator) Error!void {
    _ = try continueFrame(vm, g, .next, .undefined);
}
