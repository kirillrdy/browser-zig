const std = @import("std");
const testing = std.testing;
const js = @import("../js.zig");
const Vm = js.Vm;
const Memory = @import("Memory.zig");

const Case = struct { source: []const u8, expected: []const u8, quick: bool = true };

const cases = [_]Case{
    .{ .source = "function add(a, b) { return a + b } let r = 0; for (let i = 0; i < 50; i++) r = add(2147483600, i); r + ',' + add(-2147483648, -1) + ',' + add('a', 1) + ',' + add(0.5, 0.25)", .expected = "2147483649,-2147483649,a1,0.75" },
    .{ .source = "function mul(a, b) { return a * b } for (let i = 0; i < 50; i++) mul(i, 3); [1 / mul(0, -1), 1 / mul(-1, 0), mul(65536, 65536), mul(46341, 46341), mul('3', 2)].join()", .expected = "-Infinity,-Infinity,4294967296,2147488281,6" },
    .{ .source = "function f(a, b) { return [a % b, a >>> b, a << b, a >> b, -a, ~a, a / b].join() } for (let i = 1; i < 50; i++) f(i, 2); [1 / (-4 % 2), f(-1, 0), f(-2147483648, -1), f(7, 32), 1 / -0].join(';')", .expected = "-Infinity;NaN,4294967295,-1,-1,1,0,-Infinity;0,1,0,-1,2147483648,2147483647,2147483648;7,7,7,7,-7,-8,0.21875;-Infinity" },
    .{ .source = "class A { get v() { return 1 } } class B extends A {} const b = new B; function f(o) { return o.v } let r = ''; for (let i = 0; i < 60; i++) { if (i == 20) Object.defineProperty(B.prototype, 'v', { get() { return 2 }, configurable: true }); if (i == 40) Object.defineProperty(b, 'v', { value: 3 }); const x = f(b); if (r.at(-1) != x) r += x } r", .expected = "123" },
    .{ .source = "const p = { x: 1 }; const o = Object.create(p); function f() { return o.x } let r = ''; for (let i = 0; i < 80; i++) { if (i == 20) p.x = 'b'; if (i == 40) delete p.x; if (i == 60) Object.setPrototypeOf(o, { x: 'c' }); const v = String(f()); if (!r.endsWith(v)) r += v } r", .expected = "1bundefinedc" },
    .{ .source = "const a = { x: 1 }, b = Object.create(a), c = Object.create(b); function f() { return c.x } let r = ''; for (let i = 0; i < 60; i++) { if (i == 30) b.x = 'shadow'; const v = String(f()); if (!r.endsWith(v)) r += v } r", .expected = "1shadow" },
    .{ .source = "'use strict'; const o = { x: 1 }; function set(v) { o.x = v } let r = ''; for (let i = 0; i < 60; i++) { if (i == 30) Object.freeze(o); try { set(i) } catch (e) { r = e.name + o.x } } r", .expected = "TypeError29" },
    .{ .source = "function fill(a) { for (let i = 0; i < 40; i++) a[i] = i * 100 + 0.7; return [a[39], a[40], a[-1], a.length].join() } [fill(new Uint8Array(32)), fill(new Int16Array(40)), fill(new Uint8ClampedArray(40)), fill(new Float64Array(40)), fill(new Float32Array(2)), fill([])].join(';')", .expected = ",,,32;3900,,,40;255,,,40;3900.7,,,40;,,,2;3900.7,,,40" },
    .{ .source = "function sum() { let s = 0; for (let i = 0; i < arguments.length; i++) s += arguments[i]; return s } for (let i = 0; i < 50; i++) sum(1, i); sum(1, 2, 3) + ',' + sum(...Array(300).fill(2))", .expected = "6,600" },
    .{ .source = "const log = []; function f(n) { try { if (n % 3 == 0) throw n; if (n % 3 == 1) return 'r'; log.push('c') } catch (e) { return 'e' + e } finally { if (n > 57) log.push('f' + n) } } let r = ''; for (let i = 0; i < 60; i++) r = f(i); [r, f(3), f(4), log.length, log.at(-1)].join()", .expected = ",e3,r,22,f59" },
    .{ .source = "let q = 0; function f(a) { try { let b = a, c = a + 1; return () => [b, c].join() } finally { let x = 7, y = 8; q = x + y } } function g() { const r = []; for (let i = 0; i < 3; i++) try { let b = i; r.push(() => b); continue } finally { let x = 7; q = x } return r.map(h => h()).join() } for (let i = 0; i < 40; i++) f(i), g(); [f(1)(), g()].join(';')", .expected = "1,2;0,1,2" },
    .{ .source = "const fs = []; for (let i = 0; i < 60; i++) fs.push(() => i++); let r = 0; for (const f of fs) r += f() + f(); r", .expected = "3600" },
    .{ .source = "function* g(n) { for (let i = 0; i < n; i++) { const x = yield i; if (x) i += x } return 'end' } let r = 0; for (const v of g(100)) r += v; const it = g(9); it.next(); [r, it.next(5).value, it.return(4).value, it.next().done].join()", .expected = "4950,6,4,true" },
    .{ .source = "let depth = 0; function down(n) { depth++; return down(n + 1) + 1 } let r; try { down(0) } catch (e) { r = e.name } const first = depth; depth = 0; try { down(0) } catch (e) { r += e.name } r + (depth == first) + (depth > 1000)", .expected = "RangeErrorRangeErrortruetrue", .quick = false },
    .{ .source = "const p = new Proxy({}, { get: (t, k) => k == 'x' ? 5 : k, has: () => true }); function f(o) { return o.x } let r = 0; for (let i = 0; i < 60; i++) r += f(i % 2 ? p : { x: 1 }); r", .expected = "180" },
    .{ .source = "class C { #n = 0; static #s = 1; inc() { return ++this.#n } static has(o) { return #n in o } } const c = new C; for (let i = 0; i < 60; i++) c.inc(); let r; try { C.prototype.inc.call({}) } catch (e) { r = e.name } [c.inc(), C.has(c), C.has({}), r].join()", .expected = "61,true,false,TypeError" },
    .{ .source = "function C(v) { this.v = v; if (v % 2) return { v: 'o' } } class D extends C { constructor(v) { super(v); this.w = new.target === D } } let r; for (let i = 0; i < 61; i++) r = new D(i); const q = new D(1); [r.v, r.w, r instanceof D, q.v, q instanceof D].join()", .expected = "60,true,true,o,false" },
    .{ .source = "function t(x) { let s = ''; for (const v of x) s += v === v ? typeof v + (v == null) + !v + (v < 1) + ' ' : 'nan '; return s } for (let i = 0; i < 40; i++) t([i]); t([0, NaN, '', null, undefined, 0.5, 1n])", .expected = "numberfalsetruetrue nan stringfalsetruetrue objecttruetruetrue undefinedtruetruefalse numberfalsefalsetrue bigintfalsefalsefalse " },
    .{ .source = "var g = 1; function f() { return g } let r = ''; for (let i = 0; i < 60; i++) { if (i == 20) g = 'b'; if (i == 40) { delete globalThis.g; globalThis.g = 'c' } const v = String(f()); if (!r.endsWith(v)) r += v } r", .expected = "1bc" },
    .{ .source = "class A { #v = 1; get v() { return this.#v++ } get w() { return this.v + this.v } get deep() { return this.n-- > 0 ? this.deep + 1 : 0 } } const a = new A; function f(o) { return o.w * 2 + o.v } let s = 0; for (let i = 0; i < 60; i++) { s += f(a); a.n = 5; s += a.deep } s", .expected = "27390" },
    .{ .source = "let n = 0; const o = { get v() { if (++n > 40) throw new Error('at ' + n); return n } }; function f() { try { return o.v } catch (e) { return e.message } finally { n += 0 } } let r; for (let i = 0; i < 50; i++) r = f(); r + n", .expected = "at 5050" },
    .{ .source = "const o = { get v() { const x = this; return () => x.k }, k: 7, get list() { return [3, 1, 2].sort((a, b) => a - b) } }; function f(p) { let a = p.v, b = p.list; return a() + b[0] + b[2] } let s = 0; for (let i = 0; i < 40; i++) s += f(o); s", .expected = "440" },
    .{ .source = "const m = new Map([[1, 2]]); const p = { __proto__: { get k() { return this.j } }, j: 1 }; function f(x) { return x.k + m.size } let s = 0; for (let i = 0; i < 40; i++) { if (i == 20) Object.defineProperty(p, 'k', { value: 10 }); s += f(p) } s", .expected = "260" },
    .{ .source = "function copy(x) { const r = {}; for (const k in x) if (Object.prototype.hasOwnProperty.call(x, k)) r[k] = x[k]; return r } let r = ''; for (let i = 0; i < 60; i++) { if (i == 40) Object.defineProperty(Object.prototype, 'b', { set(v) { r += v }, configurable: true }); r += Object.keys(copy({ a: 1, b: 2 })).length } delete Object.prototype.b; r", .expected = "222222222222222222222222222222222222222211111111111111111111" },
    .{ .source = "const p = {}; function put(k, frozen) { const o = Object.create(p); if (frozen) Object.preventExtensions(o); o[k] = 1; return o.hasOwnProperty(k) ? 1 : 0 } let s = 0; for (let i = 0; i < 60; i++) s += put('z' + i % 3, i > 50); const o = Object.create(p); const before = o.hasOwnProperty('q'); p.q = 1; const mid = o.hasOwnProperty('q') + ',' + o.q; o.q = 2; const own = o.hasOwnProperty('q'); delete o.q; [s, before, mid, own, o.hasOwnProperty('q'), o.q].join()", .expected = "51,false,false,1,true,false,1" },
    .{ .source = "class P { m() { return 1 } get g() { return this.x } } class Q extends P { m() { return 2 + super.m() } } const all = [{ x: 1 }, { y: 0, x: 2 }, { a: 1, b: 2, c: 3, d: 4, e: 5, x: 3 }, Object.create({ x: 4 }), {}, new P, new Q, [], () => 1]; function f(o) { return (o.x ?? 'n') + ',' + (o.m ? o.m() : '') } function set(o, v) { o.x = v } let r; for (let i = 0; i < 90; i++) { r = []; for (const o of all) { r.push(f(o)); if (i > 60) set(o, i) } if (i == 30) P.prototype.x = 'p'; if (i == 45) delete P.prototype.x; if (i == 50) P.prototype.m = () => 9 } r.join()", .expected = "88,,88,,88,,88,,88,,88,9,88,11,88,,88," },
    .{ .source = "function f(o) { o.v = o.v + 1; return o.v } let s = ''; const mk = () => ({ v: 1 }); for (let i = 0; i < 50; i++) f(mk()); const z = Object.freeze(mk()), w = Object.defineProperty(mk(), 'v', { writable: false }), g = { get v() { return 5 }, set v(x) { s += x } }; for (let i = 0; i < 3; i++) s += [f(z), f(w), f(g), f(mk())].join(); s", .expected = "1,1,5,21,1,5,21,1,5,2" },
    .{ .source = "function f(a, b, c) { return this.k + a + (b ?? 'x') + (c ?? 'y') + arguments.length } const g = f.bind({ k: 1 }, 'a'), h = g.bind(null, 'b'), z = f.bind({ k: 2 }), e = function () { throw new Error(this) }.bind('t'), as = (async (v) => v).bind(null, 1), gen = function* (v) { yield v }.bind(null, 4); let s = ''; for (let i = 0; i < 30; i++) { let x; try { e() } catch (r) { x = r.message } s = [g('q'), h('r', 's'), z(), g(), x, as() instanceof Promise, [...gen()][0], Math.max.bind(null, 3)(2), h.call(9, 'w'), h.apply(9, ['v', 'u'])].join() } s", .expected = "1aqy2,1abr4,NaNxy0,1axy1,t,true,4,3,1abw3,1abv4" },
    .{ .source = "let log = ''; const o = { valueOf() { log += 'v'; return 2 }, toString() { log += 's'; return 'x' } }; function f(a, b) { return a - b + a[b] } for (let i = 0; i < 40; i++) f([1, 2], 1); String(f(o, 1)) + log", .expected = "NaNv" },
    .{ .source = "function f(x) { return x.slice(1) + '|' + x.concat('z') + '|' + x.indexOf('b') } let r = ''; for (let i = 0; i < 160; i++) { const v = f(i % 80 < 40 ? 'ab' : ['a', 'b']) + ';'; if (!r.endsWith(v)) r += v } for (let i = 0; i < 6; i++) r += f(i % 2 ? 'cd' : ['c', 'd']); r", .expected = "b|abz|1;b|a,b,z|1;b|abz|1;b|a,b,z|1;d|c,d,z|-1d|cdz|-1d|c,d,z|-1d|cdz|-1d|c,d,z|-1d|cdz|-1" },
    .{ .source = "const P = String.prototype; P.own = 1; function f(s) { return s.own } let r = ''; for (let i = 0; i < 280; i++) { if (i == 40) P.own = 2; if (i == 80) for (let k = 0; k < 40; k++) P['k' + k] = k; if (i == 120) delete P.own; if (i == 160) Object.prototype.own = 3; if (i == 200) for (let k = 0; k < 600; k++) Object.prototype['q' + k] = k; if (i == 240) Object.defineProperty(P, 'own', { get() { return this.length }, configurable: true }); const v = f('abcd') + ';'; if (!r.endsWith(v)) r += v } r", .expected = "1;2;undefined;3;4;" },
    .{ .source = "function A(x) { this.x = x; this.n = arguments.length; this.t = new.target === A } A.prototype.k = 'a'; class B { f = 5; constructor(a, b) { this.s = a + (b ?? '-') } } function O(v) { this.v = v; if (v == 3) throw new Error('t'); return v == 2 ? { v: 'o' } : v } function mk(i) { const a = i % 2 ? new A(i) : new A(i, 1, 2), b = new B('p'), c = new B('p', 'q', 'r'); return [a.k, a.n, a.t, a instanceof A, b.f + b.s, c.s, new O(1).v, new O(2).v].join() } let r = ''; for (let i = 0; i < 160; i++) { if (i == 80) A.prototype = { k: 'z' }; const v = mk(i); if (i == 78 || i == 159) r += v + ';' } try { new O(3) } catch (e) { r += e.message } try { B() } catch (e) { r += e.name } r", .expected = "a,3,true,true,5p-,pq,1,o;z,1,true,true,5p-,pq,1,o;tTypeError" },
    .{ .source = "const made = []; function make(C, v) { return new C(v) } class X { constructor(v) { this.v = v } } class Y extends X { constructor(v) { super(v + 1) } } function Z(v) { this.a = v; this.b = v; this.c = v; this.d = v; this.e = v; this.v = v } let s = 0; for (let i = 0; i < 300; i++) { const o = make(i % 3 == 0 ? X : i % 3 == 1 ? Y : Z, i); made.push(o); s += o.v } for (const o of made) s += o.v; let bad = ''; for (const C of [() => 1, 5, Math.max]) try { make(C, 1) } catch (e) { bad += e.name[0] } [s, make(Array, 3).length, make(Date, 0).getTime(), bad].join()", .expected = "89900,3,0,TTT" },
    .{ .source = "function f(a, b) { return [this.k, a, b, arguments.length].join('/') } const t = { k: 7 }; function g(list) { return f.apply(t, list) + ',' + Math.max.apply(null, list) } function h() { return f.apply(t) + f.apply(t, arguments) } let r; for (let i = 0; i < 100; i++) r = [g([1, 2]), g([]), g(null), g(undefined), g([1, , 3]), g(Array(20).fill(4)), g([1, 2, 3]), h(8, 9)]; try { g(5) } catch (e) { r.push(e.name) } r.join(';')", .expected = "7/1/2/2,2;7///0,-Infinity;7///0,-Infinity;7///0,-Infinity;7/1//3,NaN;7/4/4/20,4;7/1/2/3,3;7///07/8/9/2;TypeError" },
    .{ .source = "const list = []; function drop(a, b) { list.length = 0; list.push('x', 'y', 'z'); const junk = []; for (let i = 0; i < 50; i++) junk.push({ i }); return a.v + b.v + arguments[1].v } function go(i) { list.length = 0; list.push({ v: i }, { v: 1 }); return drop.apply(null, list) } let s = 0; for (let i = 0; i < 100; i++) s += go(i); function boom() { throw new Error('b') } function safe() { try { return boom.apply(null, [1, 2]) } catch (e) { return e.message } } let q = ''; for (let i = 0; i < 100; i++) q = safe(); s + q + [].concat.apply([1], [[2], 3]).join()", .expected = "5150b1,2,3" },
    .{ .source = "let log = 0; const P = { set s(v) { log += v } }; function put(o, k, v) { 'use strict'; o[k] = v } const all = 'abcdefgh'.split(''); let o; for (let i = 0; i < 100; i++) { o = Object.create(P); for (const k of all) put(o, k, i); for (const k of all) put(o, k, i + 1); put(o, 's', 1) } const z = Object.freeze({ a: 1 }); let r = ''; for (let i = 0; i < 3; i++) try { put(z, 'a', 2) } catch (e) { r += e.name[0] } const l = [1, 2, 3]; for (let i = 0; i < 50; i++) { l.push(1); put(l, 'length', 2) } put(l, '0', 'n'); put(l, 'p', 4); put(o, '1', 'i'); [log, o.a, o.h, Object.keys(o).length, z.a, r, l.length, l[0], l.p, o[1]].join()", .expected = "100,100,100,9,1,TTT,2,n,4,i" },
    .{ .source = "const y = Symbol(); function m(a, b) { return Object.assign({}, a, b) } let r; for (let i = 0; i < 60; i++) r = m({ x: 1, [y]: 2 }, { x: 3, z: 4 }); let s = 0; const t = Object.assign({ set q(v) { s += v } }, { q: 5 }); const g = Object.assign({ a: 0 }, { get a() { return 6 }, b: 1 }); const pr = {}; const w = Object.assign({ e: 1 }, { ['__proto__']: pr, u: 2 }); let f = ''; try { Object.assign(Object.freeze({ a: 1 }), { a: 2 }) } catch (e) { f = e.name } [r.x, r.z, r[y], s, g.a, g.b, Object.getPrototypeOf(w) === pr, w.u, f].join()", .expected = "3,4,2,5,6,1,true,2,TypeError" },
};

fn run(source: []const u8, threshold: u32, stress: bool) ![]const u8 {
    const vm = try Vm.create(testing.allocator);
    defer vm.destroy();
    vm.enterNative();
    vm.jit.threshold = threshold;
    _ = try js.newRealm(vm);
    if (stress) {
        vm.heap.stress = true;
        vm.heap.threshold = 0;
    }
    return vm.utf8(testing.allocator, try vm.evaluate(source, "test"));
}

fn expectSame(c: Case, threshold: u32, stress: bool) !void {
    const actual = try run(c.source, threshold, stress);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(c.expected, actual);
}

const never = std.math.maxInt(u32) - 1000;

test "compiled code behaves like the interpreter" {
    for (cases) |c| for ([_]u32{ never, 1, 100 }) |threshold| {
        try expectSame(c, threshold, false);
        if (c.quick) try expectSame(c, threshold, true);
    };
}

fn newVm() !*Vm {
    const vm = try Vm.create(testing.allocator);
    vm.enterNative();
    vm.jit.threshold = 1;
    _ = try js.newRealm(vm);
    return vm;
}

const endless = "for (;;) {}";

/// Gives the loop time to be compiled, however busy the computer is.
fn stop(vm: *Vm) void {
    for (0..500) |_| {
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        if (@atomicLoad(@TypeOf(vm.jit.compiled), &vm.jit.compiled, .monotonic) > 0) break;
    }
    @atomicStore(bool, &vm.interrupt, true, .monotonic);
}

test "an endless compiled loop can be interrupted" {
    if (!js.jit.enabled) return error.SkipZigTest;
    const vm = try newVm();
    defer vm.destroy();
    const thread = try std.Thread.spawn(.{}, stop, .{vm});
    defer thread.join();
    try testing.expectError(error.Terminated, vm.evaluate(endless, "test"));
    try testing.expect(vm.jit.compiled > 0);
}

fn work(result: *f64) void {
    const vm = Vm.create(std.heap.smp_allocator) catch return;
    defer vm.destroy();
    vm.enterNative();
    vm.jit.threshold = 1;
    _ = js.newRealm(vm) catch return;
    const v = vm.evaluate("let s = 0; function f(a) { return { a, b: a * 2 } } for (let i = 0; i < 200000; i++) s += f(i).b; s", "test") catch return;
    result.* = v.asNumber();
}

test "machines on several threads compile independently" {
    var results: [4]f64 = @splat(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, &results) |*t, *r| t.* = try std.Thread.spawn(.{}, work, .{r});
    for (threads) |t| t.join();
    for (results) |r| try testing.expectEqual(39999800000, r);
}

fn protections(m: *const Memory) !struct { executable: bool, both: bool } {
    var file = try std.Io.Dir.cwd().openFile(testing.io, "/proc/self/maps", .{});
    defer file.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(testing.io, &buffer);
    const text = try reader.interface.allocRemaining(testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(text);
    var executable = false;
    var both = false;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const dash = std.mem.findScalar(u8, line, '-') orelse continue;
        const space = std.mem.findScalar(u8, line, ' ') orelse continue;
        const start = try std.fmt.parseInt(usize, line[0..dash], 16);
        const end = try std.fmt.parseInt(usize, line[dash + 1 .. space], 16);
        if (end <= @intFromPtr(m.region.ptr) or start >= @intFromPtr(m.region.ptr) + m.region.len) continue;
        if (line[space + 3] == 'x') executable = true;
        if (line[space + 2] == 'w') both = true;
    }
    return .{ .executable = executable, .both = both };
}

test "code memory is never writable while it can run, and is reused when functions die" {
    if (!js.jit.enabled) return error.SkipZigTest;
    const vm = try newVm();
    defer vm.destroy();
    var used: usize = 0;
    for (0..30) |i| {
        _ = try vm.evaluate("for (let i = 0; i < 40; i++) (0, eval)('(function (a) { return a + ' + i + ' })(1)')", "test");
        vm.collect();
        if (i == 9) used = vm.jit.memory.?.used;
    }
    try testing.expect(vm.jit.compiled > 1000);
    try testing.expect(vm.jit.memory.?.used < used * 2);
    const p = try protections(vm.jit.memory.?);
    try testing.expect(p.executable and !p.both);
}

test "remembered lookups follow deletions and prototypes" {
    for ([_]Case{
        .{ .source = "const o = { a: 1, b: 2, c: 3 }; delete o.a; let r = ''; for (let i = 0; i < 30; i++) { o['k'] = i; const x = o.hasOwnProperty('k'); delete o['k']; r += (x ? 1 : 0) + '' + (o.hasOwnProperty('k') ? 1 : 0) + ('k' in o ? 1 : 0) } r === '100'.repeat(30) ? 'ok' : r", .expected = "ok" },
        .{ .source = "const o = { a: 1, b: 2, c: 3 }; delete o.a; let r = 0; for (let i = 0; i < 30; i++) { o['k'] = i; delete o['k']; o['k'] = 5; r += o['k'] + Object.keys(o).length } r", .expected = "240" },
        .{ .source = "const o = { a: 1, b: 2, c: 3 }; delete o.a; let r = 0; for (let i = 0; i < 30; i++) { o.k = i; delete o.k; o.k = 5; r += o.k + Object.keys(o).length } r", .expected = "240" },
        .{ .source = "const p = { k: 7 }, o = Object.create(p); o.a = 1; o.b = 2; delete o.a; let r = 0; for (let i = 0; i < 30; i++) { o.k = 1; const f = (x) => x.k; r += f(o); delete o.k; r += f(o) * 10 + (o.k === 7) } r", .expected = "2160" },
        .{ .source = "const p = { k: 7, m() { return 'p' } }; const mk = () => { const o = Object.create(p); o.a = 1; return o }; const one = mk(); one.k = 1; const two = mk(); two['m'] = () => 'own'; const o = mk(); let r = ''; for (let i = 0; i < 3; i++) r += [o.k, o['k'], o.m(), 'k' in o, o.hasOwnProperty('k'), o.hasOwnProperty('m'), one.k, two.m()].join(); r", .expected = "7,7,p,true,false,false,1,own7,7,p,true,false,false,1,own7,7,p,true,false,false,1,own" },
    }) |c| for ([_]u32{ never, 1, 100 }) |threshold| try expectSame(c, threshold, false);
}

test "JSON objects that look like the one before are read the same way" {
    for ([_]Case{
        .{ .source = "const t = [{ a: 1, b: [{ a: 2 }, { a: 3, c: { a: 4 } }] }, { a: 5, b: 6 }, { a: 7, c: 8 }, { b: 9, a: 1 }, { a: 1 }, {}, { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7 }, { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 'é漢' }]; const s = JSON.stringify(t); const o = JSON.parse(s); o[0].z = 1; [JSON.stringify(JSON.parse(s)) === s, JSON.stringify(JSON.parse(s.replace('漢', 'e'))) === s.replace('漢', 'e'), Object.keys(JSON.parse(s)[1]).join('')].join()", .expected = "true,true,ab" },
        .{ .source = "JSON.stringify(JSON.parse('[{\"a\":1,\"b\":2},{\"a\":1,\"a\":3,\"b\":2},{\"a\":1,\"\\\\u0062\":4,\"c\":1},{\"a\":1,\"b\\\\t\":1},{\"a\":1,\"7\":2,\"b\":3},{\"a\":1,\"7\":2,\"b\":3},{\"__proto__\":1,\"a\":2},{\"__proto__\":3,\"a\":4},{\"a\\\\\\\\b\":1},{\"a\\\\b\":1}]'))", .expected = "[{\"a\":1,\"b\":2},{\"a\":3,\"b\":2},{\"a\":1,\"b\":4,\"c\":1},{\"a\":1,\"b\\t\":1},{\"7\":2,\"a\":1,\"b\":3},{\"7\":2,\"a\":1,\"b\":3},{\"__proto__\":1,\"a\":2},{\"__proto__\":3,\"a\":4},{\"a\\\\b\":1},{\"a\\b\":1}]" },
        .{ .source = "['{\"a\":1,}', '[{\"a\":1},{\"a\" 1}]', '[{\"a\":1},{\"a', '[{\"a\":1},{a:1}]', '{\"a\":1', '[1 2]', '\"a'].map((x) => { try { JSON.parse(x); return 'none' } catch (e) { return e.name } }).join()", .expected = "SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError" },
    }) |c| {
        try expectSame(c, never, false);
        try expectSame(c, never, true);
    }
}

test "regular expressions find every place where they can start" {
    for ([_]Case{
        .{ .source = "const pad = 'x'.repeat(37); const f = (re, t) => { const m = re.exec(t); return m ? m.index + ':' + m[0] : '-' }; [f(/<script|<style|<link/i, pad + '<a><STYLE'), f(/<script|<style|<link/i, pad + '<'), f(/ab|c/, pad + 'c'), f(/ab|c/, 'a'), f(/a?b/, pad + 'ab'), f(/a+b/, pad + 'aab'), f(/a{2}b/, 'aaab'), f(/(?:a|b)(?:c|d)/, pad + 'acbd'), f(/a(?=b)/, 'aab'), f(/a$/, 'aa'), f(/a\\b/, 'aba'), f(/a(b|)/, pad + 'a')].join()", .expected = "40:<STYLE,-,37:c,-,37:ab,37:aab,1:aab,37:ac,1:a,1:a,2:a,37:a" },
        .{ .source = "const f = (re, t) => { const m = re.exec(t); return m ? m.index + ':' + m[0].length : '-' }; const w = '漢'.repeat(21); [f(/kx/i, w + '\\u212ax'), f(/kx/iu, w + '\\u212ax'), f(/s[^]/iu, w + '\\u017f\\u{1f600}'), f(/[é漢]b/, w + 'b'), f(/\\u{1f600}b/u, w + '\\u{1f600}b'), f(/.b/u, '\\u{1f600}b'), f(/.b/, '\\u{1f600}b'), f(/é\\u00ff/, 'é\\u0100é\\u00ff')].join()", .expected = "-,21:2,21:3,20:2,21:3,0:3,1:2,2:2" },
        .{ .source = "'<b>&amp;<i>'.replace(/<b|&a|<i/g, (m, i) => i) + ' ' + 'a1b2c3'.split(/[a-c]\\d/).length + ' ' + [...'xaxbxa'.matchAll(/x[ab]/g)].map((m) => m.index)", .expected = "0>3mp;8> 4 0,2,4" },
    }) |c| try expectSame(c, never, false);
}
