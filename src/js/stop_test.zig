const std = @import("std");
const testing = std.testing;
const js = @import("js.zig");
const Vm = js.Vm;

const endless = [_][]const u8{
    "while (true) {}",
    "(function f(n) { if (n) { f(n - 1); f(n - 1) } })(90)",
    "try { while (true) {} } catch { } finally { while (true) {} }",
    "/^(a*)*b$/.test('a'.repeat(40))",
    "/(?=(a*)*b)c/.test('a'.repeat(40))",
    "Array.prototype.indexOf.call({ length: 2 ** 53 - 1 }, 1)",
    "Array.prototype.fill.call(new Proxy({ length: 2 ** 53 - 1 }, { set: () => true }), 1)",
    "Array.prototype.sort.call({ length: 2 ** 53 - 1 })",
    "function* g() { while (true) yield 1 } for (const x of g());",
    "new Float64Array(4).sort(() => { while (true); })",
    "Promise.resolve().then(function f() { return Promise.resolve().then(f) }); 0",
    "(async () => { while (true) await 0 })(); 0",
    "new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 7, 5, 1, 1, 102, 0, 0, 10, 9, 1, 7, 0, 3, 64, 12, 0, 11, 11]))).exports.f()",
    "new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 5, 1, 96, 1, 127, 0, 3, 2, 1, 0, 7, 5, 1, 1, 102, 0, 0, 10, 23, 1, 21, 0, 32, 0, 4, 64, 32, 0, 65, 1, 107, 16, 0, 32, 0, 65, 1, 107, 16, 0, 11, 11]))).exports.f(90)",
};

fn stopSoon(vm: *Vm) void {
    testing.io.sleep(.fromMilliseconds(15), .awake) catch {};
    vm.stop();
}

fn runUntilStopped(source: []const u8, threshold: u32) !void {
    const vm = try Vm.create(testing.allocator);
    defer vm.destroy();
    vm.enterNative();
    vm.jit.threshold = threshold;
    _ = try js.newRealm(vm);
    const thread = try std.Thread.spawn(.{}, stopSoon, .{vm});
    defer thread.join();
    _ = try vm.evaluate(source, "test");
    try vm.runJobs();
}

test "any endless work can be stopped from another thread" {
    const never = std.math.maxInt(u32) - 1000;
    for (endless) |source| for ([_]u32{ never, 1, 600 }) |threshold| {
        errdefer std.debug.print("{s} at {d}\n", .{ source, threshold });
        try testing.expectError(error.Terminated, runUntilStopped(source, threshold));
    };
}

test "objects with a few large indices stay small" {
    var budget: js.Budget = .{ .backing = testing.allocator, .limit = 32 << 20 };
    const vm = try Vm.createWith(budget.allocator(), .{ .stack_size = 1 << 16, .marking = testing.allocator, .budget = &budget });
    defer vm.destroy();
    vm.enterNative();
    _ = try js.newRealm(vm);
    const v = try vm.evaluate("const e = {}; for (let i = 0; i < 31; i++) e[e['f' + i] = 2 ** i] = 'f' + i; const a = []; for (let i = 0; i < 20000; i += 2) a[i] = i; [Object.keys(e).length, e[2 ** 30], e[1], a.length, a[19998]].join()", "test");
    try testing.expectEqualStrings("62,f30,f0,19999,19998", (try v.asString().slice(&vm.heap)).narrow);
}

test "a machine that runs out of its budget throws or fails, and leaves nothing behind" {
    for ([_][]const u8{
        "const a = []; while (true) a.push({ a, b: [1, 2, 3], c: 'x' + a.length })",
        "let s = 'x'; const all = []; while (true) { s += s; all.push(s.charCodeAt(1), new Uint8Array(1 << 20)) }",
        "const m = new Map; for (let i = 0; ; i++) m.set(i, new Float64Array(1000))",
        "new WebAssembly.Memory({ initial: 60000 })",
        "const o = {}; for (let i = 0; ; i++) o['p' + i] = () => i",
    }) |source| for ([_]usize{ 40 << 20, 45 << 20, 61 << 20 }) |limit| {
        var budget: js.Budget = .{ .backing = testing.allocator, .limit = limit };
        const vm = try Vm.createWith(budget.allocator(), .{ .stack_size = 1 << 18, .least_threshold = 8 << 20, .marking = testing.allocator, .budget = &budget });
        defer testing.expectEqual(0, budget.used.load(.monotonic)) catch @panic("memory is still counted");
        defer vm.destroy();
        vm.enterNative();
        _ = try js.newRealm(vm);
        if (vm.evaluate(source, "test")) |_| return error.NeverFailed else |err| if (err == error.Terminated) return err;
    };
}
