const std = @import("std");
const Heap = @import("../Heap.zig");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const Object = @import("../object.zig").Object;
const helpers = @import("helpers.zig");

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct() or c.new_target == Value.object(c.callee)) return vm.throwType("Abstract class Iterator not directly constructable", .{});
    return .object(try vm.newObjectWith(try vm.prototypeFor(c.new_target, .iterator_prototype), .object));
}

const source =
    \\(function (Iterator, prototype) {
    \\  "use strict";
    \\  const call = Function.prototype.call.bind(Function.prototype.call);
    \\  const check = (o) => { if (Object(o) !== o) throw new TypeError("Iterator helper called on non-object"); return o; };
    \\  const callable = (o, f) => { if (typeof f !== "function") { close(o); throw new TypeError(String(typeof f) + " is not a function"); } };
    \\  const close = (o) => { const r = o.return; if (r !== undefined && r !== null) { const x = call(r, o); check(x); } };
    \\  const quiet = (o) => { try { close(o); } catch {} };
    \\  const count = (o, n) => { let x; try { x = Number(n); } catch (e) { quiet(o); throw e; } if (x !== x) { quiet(o); throw new RangeError(n + " must be positive"); } x = Math.trunc(x); if (x < 0) { quiet(o); throw new RangeError(n + " must be positive"); } return x; };
    \\  const generatorPrototype = Object.getPrototypeOf(function* () {}).prototype;
    \\  const next = generatorPrototype.next, finish = generatorPrototype.return;
    \\  const states = new WeakMap(), get = WeakMap.prototype.get, set = WeakMap.prototype.set;
    \\  const helperPrototype = Object.create(prototype);
    \\  const define = (o, name, value) => Object.defineProperty(o, name, { value, writable: true, enumerable: false, configurable: true });
    \\  const state = (o) => { const s = call(get, states, o); if (!s) throw new TypeError("next method called on incompatible receiver"); return s; };
    \\  const make = (generator, underlying) => { const o = Object.create(helperPrototype); call(set, states, o, { generator, underlying, started: false, done: false }); return o; };
    \\  const methods = {
    \\    next() { const s = state(this); s.started = true; return call(next, s.generator); },
    \\    return() { const s = state(this); if (!s.started) { s.started = true; call(finish, s.generator); if (!s.done) { s.done = true; for (const u of s.underlying) close(u); } return { value: undefined, done: true }; } return call(finish, s.generator); },
    \\  };
    \\  define(helperPrototype, "next", methods.next);
    \\  define(helperPrototype, "return", methods.return);
    \\  Object.defineProperty(helperPrototype, Symbol.toStringTag, { value: "Iterator Helper", configurable: true });
    \\  function* mapped(o, n, f) { let i = 0, ok = true; try { while (true) { ok = false; const r = check(call(n, o)); if (r.done) return; const v = r.value; ok = true; yield f(v, i++); } } catch (e) { if (ok) { ok = false; quiet(o); } throw e; } finally { if (ok) close(o); } }
    \\  function* filtered(o, n, f) { let i = 0, ok = true; try { while (true) { ok = false; const r = check(call(n, o)); if (r.done) return; const v = r.value; ok = true; if (f(v, i++)) yield v; } } catch (e) { if (ok) { ok = false; quiet(o); } throw e; } finally { if (ok) close(o); } }
    \\  function* taken(o, n, limit) { let ok = true; try { while (true) { if (limit === 0) return; if (limit !== Infinity) limit--; ok = false; const r = check(call(n, o)); if (r.done) return; const v = r.value; ok = true; yield v; } } finally { if (ok) close(o); } }
    \\  function* dropped(o, n, limit) { let ok = false; try { while (limit > 0) { if (limit !== Infinity) limit--; if (check(call(n, o)).done) return; } while (true) { ok = false; const r = check(call(n, o)); if (r.done) return; const v = r.value; ok = true; yield v; } } finally { if (ok) close(o); } }
    \\  const flattenable = (v, strings) => { if (!(strings && typeof v === "string")) check(v); const m = v[Symbol.iterator]; if (m === undefined || m === null) return check(v); return check(call(m, v)); };
    \\  function* flattened(o, n, f) { let i = 0, ok = true; try { while (true) { ok = false; const r = check(call(n, o)); if (r.done) return; const v = r.value; ok = true; const inner = flattenable(f(v, i++), false), m = inner.next; let open = true; try { while (true) { open = false; const x = check(call(m, inner)); if (x.done) break; const y = x.value; open = true; yield y; } } finally { if (open) close(inner); } } } catch (e) { if (ok) { ok = false; quiet(o); } throw e; } finally { if (ok) close(o); } }
    \\  function* wrapped(o, n) { let ok = true; try { while (true) { ok = false; const r = check(call(n, o)); if (r.done) return; const v = r.value; ok = true; yield v; } } finally { if (ok) close(o); } }
    \\  const list = {
    \\    map(mapper) { check(this); callable(this, mapper); return make(mapped(this, this.next, mapper), [this]); },
    \\    filter(predicate) { check(this); callable(this, predicate); return make(filtered(this, this.next, predicate), [this]); },
    \\    take(limit) { check(this); limit = count(this, limit); return make(taken(this, this.next, limit), [this]); },
    \\    drop(limit) { check(this); limit = count(this, limit); return make(dropped(this, this.next, limit), [this]); },
    \\    flatMap(mapper) { check(this); callable(this, mapper); return make(flattened(this, this.next, mapper), [this]); },
    \\    reduce(reducer) { check(this); callable(this, reducer); const n = this.next; let i = 0, a; if (arguments.length > 1) a = arguments[1]; else { const r = check(call(n, this)); if (r.done) throw new TypeError("Reduce of a done iterator with no initial value"); a = r.value; i = 1; } while (true) { const r = check(call(n, this)); if (r.done) return a; const v = r.value; try { a = reducer(a, v, i++); } catch (e) { quiet(this); throw e; } } },
    \\    toArray() { check(this); const n = this.next, out = []; while (true) { const r = check(call(n, this)); if (r.done) return out; out[out.length] = r.value; } },
    \\    forEach(fn) { check(this); callable(this, fn); const n = this.next; let i = 0; while (true) { const r = check(call(n, this)); if (r.done) return; const v = r.value; try { fn(v, i++); } catch (e) { quiet(this); throw e; } } },
    \\    some(predicate) { check(this); callable(this, predicate); const n = this.next; let i = 0; while (true) { const r = check(call(n, this)); if (r.done) return false; const v = r.value; let x; try { x = predicate(v, i++); } catch (e) { quiet(this); throw e; } if (x) { close(this); return true; } } },
    \\    every(predicate) { check(this); callable(this, predicate); const n = this.next; let i = 0; while (true) { const r = check(call(n, this)); if (r.done) return true; const v = r.value; let x; try { x = predicate(v, i++); } catch (e) { quiet(this); throw e; } if (!x) { close(this); return false; } } },
    \\    find(predicate) { check(this); callable(this, predicate); const n = this.next; let i = 0; while (true) { const r = check(call(n, this)); if (r.done) return undefined; const v = r.value; let x; try { x = predicate(v, i++); } catch (e) { quiet(this); throw e; } if (x) { close(this); return v; } } },
    \\  };
    \\  for (const name of Object.keys(list)) define(prototype, name, list[name]);
    \\  const wrapPrototype = Object.create(prototype);
    \\  const wraps = new WeakMap();
    \\  const wrap = { next() { const w = call(get, wraps, this); return call(w.n, w.o); }, return() { const { o } = call(get, wraps, this); const r = o.return; if (r === undefined || r === null) return { value: undefined, done: true }; return check(call(r, o)); } };
    \\  define(wrapPrototype, "next", wrap.next);
    \\  define(wrapPrototype, "return", wrap.return);
    \\  define(Iterator, "from", { from(value) { const o = flattenable(value, true), n = o.next; if (Object.prototype.isPrototypeOf.call(prototype, o)) return o; const w = Object.create(wrapPrototype); call(set, wraps, w, { o, n }); return w; } }.from);
    \\  const accessor = (key, initial) => Object.defineProperty(prototype, key, { get: { get() { return initial; } }.get, set: { set(v) { check(this); if (this === prototype) throw new TypeError("Cannot assign to this property"); if (Object.prototype.hasOwnProperty.call(this, key)) this[key] = v; else Object.defineProperty(this, key, { value: v, writable: true, enumerable: true, configurable: true }); } }.set, enumerable: false, configurable: true });
    \\  accessor(Symbol.toStringTag, "Iterator");
    \\  accessor("constructor", Iterator);
    \\})
;

fn load(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    const key = try vm.keyFrom("Iterator");
    const p = vm.realm.get(.iterator_prototype);
    const f = n.captures[0];
    _ = try vm.deleteOwn(p, vm.name(.constructor));
    try vm.define(vm.realm.global, key, f, .method);
    _ = try vm.call(try vm.evaluate(source, ""), .undefined, &.{ f, .object(p) });
    return f;
}

fn replace(vm: *Vm, c: *const Call) Error!Value {
    try vm.define(vm.realm.global, try vm.keyFrom("Iterator"), c.arg(0), .method);
    return .undefined;
}

const lazy = [_]struct { []const u8, u8 }{ .{ "map", 1 }, .{ "filter", 1 }, .{ "take", 1 }, .{ "drop", 1 }, .{ "flatMap", 1 }, .{ "reduce", 1 }, .{ "toArray", 0 }, .{ "forEach", 1 }, .{ "some", 1 }, .{ "every", 1 }, .{ "find", 1 } };

fn loadMethod(vm: *Vm, c: *const Call) Error!Value {
    const p = vm.realm.get(.iterator_prototype);
    const key = c.native().captures[0];
    _ = try vm.get(.object(vm.realm.global), try vm.keyFrom("Iterator"));
    const f = try vm.get(.object(p), key);
    if (f == Value.object(c.callee)) return vm.throwType("Iterator helper is not available", .{});
    return try vm.call(f, c.this, c.args);
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.realm.get(.iterator_prototype);
    try helpers.thisMethod(vm, p, "@@iterator");
    try helpers.thisMethod(vm, vm.realm.get(.async_iterator_prototype), "@@asyncIterator");
    for (lazy) |m| {
        const name = try vm.keyFrom(m[0]);
        try vm.define(p, name, .object(try vm.newNative(name, loadMethod, .{ .length = m[1], .captures = .{ name, .undefined, .undefined } })), .method);
    }
    const key = try vm.keyFrom("Iterator");
    const f = try vm.newNative(key, constructor, .{ .constructor = true });
    try vm.define(f, vm.name(.prototype), .object(p), .constant);
    const getter = try vm.newNative(key, load, .{ .captures = .{ .object(f), .undefined, .undefined } });
    const setter = try vm.newNative(key, replace, .{ .length = 1 });
    try vm.defineAccessor(vm.realm.global, key, getter, setter, .{ .configurable = true });
}
