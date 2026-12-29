const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("value.zig").Value;
const Object = @import("object.zig").Object;
const generator = @import("generator.zig");
const Module = @import("Module.zig");

pub const Capability = struct {
    promise: Value,
    resolve: Value = .undefined,
    reject: Value = .undefined,

    fn trace(c: Capability, h: *Heap) void {
        h.mark(c.promise);
        h.mark(c.resolve);
        h.mark(c.reject);
    }

    pub fn settle(c: Capability, vm: *Vm, state: Promise.State, v: Value) Error!void {
        if (c.promise == .undefined) return;
        if (c.resolve == .undefined) {
            const p = c.promise.asObject();
            return if (state == .fulfilled) resolve(vm, p, v) else reject(vm, p, v);
        }
        _ = try vm.call(if (state == .fulfilled) c.resolve else c.reject, .undefined, &.{v});
    }
};

pub const Reaction = union(enum) {
    functions: struct { fulfilled: Value, rejected: Value, capability: Capability },
    generator: *generator.Generator,
    module: *Module,

    fn trace(r: Reaction, h: *Heap) void {
        switch (r) {
            .functions => |f| {
                h.mark(f.fulfilled);
                h.mark(f.rejected);
                f.capability.trace(h);
            },
            .generator => |g| h.markCell(g),
            .module => |m| h.markCell(m),
        }
    }
};

pub const Promise = struct {
    state: State = .pending,
    result: Value = .undefined,
    reactions: std.ArrayList(Reaction) = .empty,
    handled: bool = false,

    pub const State = enum { pending, fulfilled, rejected };

    pub fn trace(p: *Promise, h: *Heap) void {
        h.mark(p.result);
        for (p.reactions.items) |r| r.trace(h);
    }

    pub fn finalize(p: *Promise, gpa: Allocator) void {
        p.reactions.deinit(gpa);
    }
};

pub const Job = union(enum) {
    reaction: struct { reaction: Reaction, state: Promise.State, value: Value },
    thenable: struct { promise: *Object, thenable: Value, then: Value },
    callback: struct { function: Value, this: Value = .undefined, argument: Value = .empty },

    pub fn trace(j: *const Job, h: *Heap) void {
        switch (j.*) {
            .reaction => |r| {
                r.reaction.trace(h);
                h.mark(r.value);
            },
            .thenable => |t| {
                h.markCell(t.promise);
                h.mark(t.thenable);
                h.mark(t.then);
            },
            .callback => |c| {
                h.mark(c.function);
                h.mark(c.this);
                h.mark(c.argument);
            },
        }
    }

    pub fn run(j: Job, vm: *Vm) Error!void {
        const saved = vm.realm;
        defer vm.realm = saved;
        switch (j) {
            .reaction => |r| switch (r.reaction) {
                .functions => |f| {
                    const handler = if (r.state == .fulfilled) f.fulfilled else f.rejected;
                    if (!Vm.isCallable(handler)) return f.capability.settle(vm, r.state, r.value);
                    vm.realm = vm.functionRealm(handler.asObject());
                    const v = vm.call(handler, .undefined, &.{r.value}) catch |err| {
                        if (err != error.JsException) return err;
                        return f.capability.settle(vm, .rejected, vm.exception);
                    };
                    return f.capability.settle(vm, .fulfilled, v);
                },
                .generator => |g| return generator.continueAfterAwait(vm, g, if (r.state == .fulfilled) .next else .throw, r.value),
                .module => |m| return m.evaluationSettled(vm, r.state == .fulfilled, r.value),
            },
            .thenable => |t| {
                vm.realm = vm.functionRealm(t.then.asObject());
                const on_resolve, const on_reject = try resolvingFunctions(vm, t.promise);
                _ = vm.call(t.then, t.thenable, &.{ on_resolve, on_reject }) catch |err| {
                    if (err != error.JsException) return err;
                    _ = try vm.call(on_reject, .undefined, &.{vm.exception});
                };
            },
            .callback => |c| {
                if (c.function.isObject()) vm.realm = vm.functionRealm(c.function.asObject());
                _ = vm.call(c.function, c.this, if (c.argument == .empty) &.{} else &.{c.argument}) catch |err| {
                    if (err != error.JsException) return err;
                    if (vm.host.unhandled_rejection) |report| report(vm.host.context.?, vm, try rejectedWith(vm, vm.exception));
                };
            },
        }
    }
};

fn rejectedWith(vm: *Vm, reason: Value) Error!*Object {
    const o = try new(vm);
    of(o).state = .rejected;
    of(o).result = reason;
    return o;
}

pub fn enqueue(vm: *Vm, job: Job) Error!void {
    try vm.jobs.append(vm.gpa, job);
    if (vm.host.job_queued) |f| f(vm.host.context.?);
}

pub fn new(vm: *Vm) Error!*Object {
    return newWith(vm, vm.realm.get(.promise_prototype));
}

fn newWith(vm: *Vm, prototype: *Object) Error!*Object {
    const p = try vm.heap.create(Promise);
    p.* = .{};
    return try vm.newCellObject(prototype, .promise, p);
}

pub fn of(o: *Object) *Promise {
    return o.cell(Promise);
}

fn settleNow(vm: *Vm, o: *Object, state: Promise.State, v: Value) Error!void {
    const p = of(o);
    if (p.state != .pending) return;
    p.state = state;
    p.result = v;
    var reactions = p.reactions;
    p.reactions = .empty;
    defer reactions.deinit(vm.gpa);
    if (state == .rejected and !p.handled) if (vm.host.unhandled_rejection) |f| f(vm.host.context.?, vm, o);
    for (reactions.items) |r| try enqueue(vm, .{ .reaction = .{ .reaction = r, .state = state, .value = v } });
}

pub fn reject(vm: *Vm, o: *Object, reason: Value) Error!void {
    return settleNow(vm, o, .rejected, reason);
}

pub fn resolve(vm: *Vm, o: *Object, v: Value) Error!void {
    if (v.isObject()) {
        if (v.asObject() == o) return reject(vm, o, .object(try vm.newError(.type_error, "Chaining cycle detected for promise #<Promise>")));
        const f = vm.get(v, vm.name(.then)) catch |err| {
            if (err != error.JsException) return err;
            return reject(vm, o, vm.exception);
        };
        if (Vm.isCallable(f)) return enqueue(vm, .{ .thenable = .{ .promise = o, .thenable = v, .then = f } });
    }
    return settleNow(vm, o, .fulfilled, v);
}

fn resolvingFunction(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    const flag = n.captures[1].asObject();
    if (flag.length != 0) return .undefined;
    flag.length = 1;
    const p = n.captures[0].asObject();
    if (n.magic == 0) try resolve(vm, p, c.arg(0)) else try reject(vm, p, c.arg(0));
    return .undefined;
}

pub fn resolvingFunctions(vm: *Vm, o: *Object) Error!struct { Value, Value } {
    const flag: Value = .object(try vm.newObject());
    const captures: [3]Value = .{ .object(o), flag, .undefined };
    const a = try vm.newNative(vm.name(.empty), resolvingFunction, .{ .length = 1, .captures = captures });
    const b = try vm.newNative(vm.name(.empty), resolvingFunction, .{ .length = 1, .captures = captures, .magic = 1 });
    return .{ .object(a), .object(b) };
}

pub fn react(vm: *Vm, o: *Object, r: Reaction) Error!void {
    const p = of(o);
    p.handled = true;
    if (p.state == .pending) return p.reactions.append(vm.gpa, r);
    return enqueue(vm, .{ .reaction = .{ .reaction = r, .state = p.state, .value = p.result } });
}

pub fn then(vm: *Vm, o: *Object, fulfilled: Value, rejected: Value, capability: Capability) Error!Value {
    try react(vm, o, .{ .functions = .{ .fulfilled = fulfilled, .rejected = rejected, .capability = capability } });
    return capability.promise;
}

pub fn coerce(vm: *Vm, v: Value) Error!*Object {
    if (v.isObject() and v.asObject().class == .promise) {
        const constructor = try vm.get(v, vm.name(.constructor));
        if (constructor == Value.object(vm.realm.get(.promise))) return v.asObject();
    }
    const p = try new(vm);
    try resolve(vm, p, v);
    return p;
}

fn promiseResolve(vm: *Vm, constructor: Value, v: Value) Error!Value {
    if (v.isObject() and v.asObject().class == .promise and try vm.get(v, vm.name(.constructor)) == constructor) return v;
    const c = try newCapability(vm, constructor);
    try c.settle(vm, .fulfilled, v);
    return c.promise;
}

fn capabilityExecutor(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    if (n.captures[0] != .undefined or n.captures[1] != .undefined) return vm.throwType("Promise executor has already been invoked with non-undefined arguments", .{});
    n.captures[0] = c.arg(0);
    n.captures[1] = c.arg(1);
    return .undefined;
}

pub fn newCapability(vm: *Vm, constructor: Value) Error!Capability {
    if (constructor == Value.object(vm.realm.get(.promise))) return .{ .promise = .object(try new(vm)) };
    if (!Vm.isConstructor(constructor)) return vm.throwType("Promise resolve or reject function is not callable", .{});
    const executor = try vm.newNative(vm.name(.empty), capabilityExecutor, .{ .length = 2 });
    const p = try vm.construct(constructor, &.{.object(executor)}, constructor);
    const n = executor.cell(@import("function.zig").Native);
    if (!Vm.isCallable(n.captures[0]) or !Vm.isCallable(n.captures[1])) return vm.throwType("Promise resolve or reject function is not callable", .{});
    return .{ .promise = p, .resolve = n.captures[0], .reject = n.captures[1] };
}

fn constructorFn(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Promise constructor cannot be invoked without 'new'", .{});
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("Promise resolver is not a function", .{});
    const o = try newWith(vm, try vm.prototypeFor(c.new_target, .promise_prototype));
    const on_resolve, const on_reject = try resolvingFunctions(vm, o);
    _ = vm.call(c.arg(0), .undefined, &.{ on_resolve, on_reject }) catch |err| {
        if (err != error.JsException) return err;
        _ = try vm.call(on_reject, .undefined, &.{vm.exception});
    };
    return .object(o);
}

fn speciesOf(vm: *Vm, o: Value) Error!Value {
    const fallback: Value = .object(vm.realm.get(.promise));
    return @import("builtins/helpers.zig").speciesConstructor(vm, o, fallback);
}

fn thenMethod(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .promise) return vm.throwType("Method Promise.prototype.then called on incompatible receiver", .{});
    const capability = try newCapability(vm, try speciesOf(vm, c.this));
    return then(vm, c.this.asObject(), c.arg(0), c.arg(1), capability);
}

fn catchMethod(vm: *Vm, c: *const Call) Error!Value {
    return try vm.invoke(c.this, vm.name(.then), &.{ .undefined, c.arg(0) });
}

fn finallyMethod(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("Promise.prototype.finally called on a non-object", .{});
    const constructor = try speciesOf(vm, c.this);
    if (!Vm.isCallable(c.arg(0))) return try vm.invoke(c.this, vm.name(.then), &.{ c.arg(0), c.arg(0) });
    const captures: [3]Value = .{ c.arg(0), constructor, .undefined };
    const a = try vm.newNative(vm.name(.empty), finallyHandler, .{ .length = 1, .captures = captures });
    const b = try vm.newNative(vm.name(.empty), finallyHandler, .{ .length = 1, .captures = captures, .magic = 1 });
    return try vm.invoke(c.this, vm.name(.then), &.{ .object(a), .object(b) });
}

fn finallyHandler(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    const r = try vm.call(n.captures[0], .undefined, &.{});
    const p = try promiseResolve(vm, n.captures[1], r);
    const f = try vm.newNative(vm.name(.empty), finallyValue, .{ .captures = .{ c.arg(0), .undefined, .undefined }, .magic = n.magic });
    return try vm.invoke(p, vm.name(.then), &.{.object(f)});
}

fn finallyValue(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    return if (n.magic == 1) vm.throw(n.captures[0]) else n.captures[0];
}

fn resolveStatic(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("PromiseResolve called on non-object", .{});
    return promiseResolve(vm, c.this, c.arg(0));
}

fn rejectStatic(vm: *Vm, c: *const Call) Error!Value {
    const capability = try newCapability(vm, c.this);
    try capability.settle(vm, .rejected, c.arg(0));
    return capability.promise;
}

fn withResolvers(vm: *Vm, c: *const Call) Error!Value {
    var capability = try newCapability(vm, c.this);
    if (capability.resolve == .undefined) capability.resolve, capability.reject = try resolvingFunctions(vm, capability.promise.asObject());
    const o = try vm.newObject();
    try vm.createData(o, vm.name(.promise), capability.promise);
    try vm.createData(o, vm.name(.resolve), capability.resolve);
    try vm.createData(o, vm.name(.reject), capability.reject);
    return .object(o);
}

const Combinator = enum(u32) { all, all_settled, any, race };

const Combine = struct {
    vm: *Vm,
    constructor: Value,
    capability: Capability,
    resolve: Value,
    results: *Object,
    remaining: *Object,
    kind: Combinator,
    index: u32 = 0,
};

fn combinator(vm: *Vm, c: *const Call) Error!Value {
    var capability = try newCapability(vm, c.this);
    combine(vm, c, &capability) catch |err| {
        if (err != error.JsException) return err;
        try capability.settle(vm, .rejected, vm.exception);
    };
    return capability.promise;
}

fn combine(vm: *Vm, c: *const Call, capability: *Capability) Error!void {
    if (capability.resolve == .undefined) capability.resolve, capability.reject = try resolvingFunctions(vm, capability.promise.asObject());
    const f = try vm.get(c.this, vm.name(.resolve));
    if (!Vm.isCallable(f)) return vm.throwType("Promise resolve or reject function is not callable", .{});
    var state: Combine = .{
        .vm = vm,
        .constructor = c.this,
        .capability = capability.*,
        .resolve = f,
        .results = try vm.newArray(&.{}),
        .remaining = try vm.newObject(),
        .kind = @fromBackingInt(@intCast(c.native().magic)),
    };
    state.remaining.length = 1;
    try vm.iterate(c.arg(0), &state, combineOne);
    if (state.kind == .race) return;
    state.remaining.length -= 1;
    if (state.remaining.length == 0) try finishCombine(vm, state.kind, state.results, state.capability.resolve, state.capability.reject);
}

fn finishCombine(vm: *Vm, kind: Combinator, results: *Object, on_resolve: Value, on_reject: Value) Error!void {
    if (kind == .any) {
        const e = try vm.newObjectFrom(.aggregate_error_prototype, .error_);
        e.data = .{ .value = .undefined };
        try e.addProperty(&vm.heap, vm.name(.message), try vm.newString("All promises were rejected"), .method);
        try e.addProperty(&vm.heap, vm.name(.errors), .object(results), .method);
        _ = try vm.call(on_reject, .undefined, &.{.object(e)});
    } else _ = try vm.call(on_resolve, .undefined, &.{.object(results)});
}

fn combineOne(s: *Combine, v: Value) Error!void {
    const vm = s.vm;
    const p = try vm.call(s.resolve, s.constructor, &.{v});
    if (s.kind == .race) {
        _ = try vm.invoke(p, vm.name(.then), &.{ s.capability.resolve, s.capability.reject });
        return;
    }
    try s.results.push(&vm.heap, .undefined);
    s.remaining.length += 1;
    const shared = try vm.newObject();
    shared.inline_slots[0..4].* = .{ s.capability.resolve, s.capability.reject, .int(@intCast(s.index)), .undefined };
    shared.shape = try packedShape(vm);
    s.index += 1;
    const captures: [3]Value = .{ .object(s.results), .object(s.remaining), .object(shared) };
    const base: u32 = @backingInt(s.kind) * 2;
    const a: Value = if (s.kind == .any) s.capability.resolve else .object(try vm.newNative(vm.name(.empty), combineElement, .{ .length = 1, .magic = base, .captures = captures }));
    const b: Value = if (s.kind == .all) s.capability.reject else .object(try vm.newNative(vm.name(.empty), combineElement, .{ .length = 1, .magic = base + 1, .captures = captures }));
    _ = try vm.invoke(p, vm.name(.then), &.{ a, b });
}

fn packedShape(vm: *Vm) Error!*@import("object.zig").Shape {
    var shape = try Object.shapeFor(&vm.heap, vm.realm.get(.object_prototype));
    for ([_]Vm.Name{ .resolve, .reject, .index, .done }) |n| shape = try shape.add(&vm.heap, vm.name(n), .data);
    return shape;
}

fn combineElement(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    const shared = n.captures[2].asObject();
    if (shared.inline_slots[3] != .undefined) return .undefined;
    shared.inline_slots[3] = .true;
    const kind: Combinator = @fromBackingInt(@intCast(n.magic / 2));
    const is_reject = n.magic & 1 == 1;
    var v = c.arg(0);
    if (kind == .all_settled) {
        const o = try vm.newObject();
        try vm.createData(o, vm.name(.status), vm.name(if (is_reject) .rejected else .fulfilled));
        try vm.createData(o, vm.name(if (is_reject) .reason else .value), v);
        v = .object(o);
    }
    const results = n.captures[0].asObject();
    results.elements[@intCast(shared.inline_slots[2].asInt())] = v;
    const remaining = n.captures[1].asObject();
    remaining.length -= 1;
    if (remaining.length == 0) try finishCombine(vm, kind, results, shared.inline_slots[0], shared.inline_slots[1]);
    return .undefined;
}

pub fn install(vm: *Vm) Error!void {
    const helpers = @import("builtins/helpers.zig");
    const p = vm.realm.get(.promise_prototype);
    const constructor = try helpers.constructor(vm, "Promise", constructorFn, 1, p);
    vm.realm.set(.promise, constructor);
    try helpers.methods(vm, p, &.{ .{ "then", thenMethod, 2 }, .{ "catch", catchMethod, 1 }, .{ "finally", finallyMethod, 1 } });
    try helpers.tag(vm, p, "Promise");
    try helpers.methods(vm, constructor, &.{ .{ "resolve", resolveStatic, 1 }, .{ "reject", rejectStatic, 1 }, .{ "withResolvers", withResolvers, 0 } });
    try helpers.speciesGetter(vm, constructor);
    inline for (.{ "all", "allSettled", "any", "race" }, 0..) |own, i| {
        const f = try vm.newNative(try vm.keyFrom(own), combinator, .{ .length = 1, .magic = i });
        try vm.define(constructor, try vm.keyFrom(own), .object(f), .method);
    }
}
