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
    .{ .source = "let log = ''; const o = { valueOf() { log += 'v'; return 2 }, toString() { log += 's'; return 'x' } }; function f(a, b) { return a - b + a[b] } for (let i = 0; i < 40; i++) f([1, 2], 1); String(f(o, 1)) + log", .expected = "NaNv" },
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

fn stop(vm: *Vm) void {
    testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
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
