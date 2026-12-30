const std = @import("std");
const testing = std.testing;
const io = @import("../../platform.zig").testing_io;
const gpa = testing.allocator;
const web = @import("../test.zig");
const Harness = web.Harness;

const Case = struct { []const u8, []const u8 };

const Fixture = struct {
    site: web.Site,
    h: *Harness,

    fn init(f: *Fixture) !void {
        try f.site.start();
        errdefer f.site.stop();
        f.h = try Harness.init();
        errdefer f.h.deinit();
        f.h.engine.threads.shared.limits.patience_ms = 60_000;
        try f.open("/threads/");
    }

    fn deinit(f: *Fixture) void {
        f.h.deinit();
        f.site.stop();
    }

    fn open(f: *Fixture, path: []const u8) !void {
        const url = try f.site.url(path);
        defer gpa.free(url);
        try f.h.load(.{ .url = url });
    }

    fn check(f: *Fixture, cases: []const Case) !void {
        for (cases) |c| {
            errdefer std.debug.print("in {s}\n", .{c[0]});
            const code = try std.fmt.allocPrint(gpa, "setTimeout(() => done((async () => {{ {s} }})()))", .{c[0]});
            defer gpa.free(code);
            _ = try f.h.eval("log = []");
            _ = try f.h.eval(code);
            try f.h.waitFor("String(log.at(-1))");
            try f.h.expect("log.join()", c[1]);
        }
    }

    fn waitForNone(f: *Fixture) !void {
        for (0..30_000) |_| {
            try f.h.settle();
            if (f.h.engine.threads.children.items.len == 0) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.StillRunning;
    }
};

test "a busy worker holds up neither the page nor other workers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.check(&.{
        .{
            \\ const busy = start(), other = start(); await busy.run(() => 1);
            \\ busy.postMessage([0, "(() => { while (true); })", []]);
            \\ let ticks = 0; const timer = setInterval(() => ticks++, 1);
            \\ const answers = []; for (let i = 0; i < 5; i++) answers.push(await other.run((i) => i * 2, i));
            \\ while (ticks < 5) await wait(1);
            \\ clearInterval(timer); busy.terminate(); other.terminate();
            \\ return answers.join(" ");
            ,
            "0 2 4 6 8,done",
        },
    });
    try f.waitForNone();
}

const endless = [_][]const u8{
    "while (true);",
    "for (let i = 0; ; i++) if (i > 1e4) self.x = i;",
    "/^(a*)*b$/.test('a'.repeat(50))",
    "new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 7, 5, 1, 1, 102, 0, 0, 10, 9, 1, 7, 0, 3, 64, 12, 0, 11, 11]))).exports.f()",
    "Array.prototype.indexOf.call({ length: 2 ** 53 - 1 }, 1)",
    "Promise.resolve().then(function f() { return Promise.resolve().then(f); })",
    "const inner = new Worker('data:,while(true);'); while (true);",
    "try { while (true); } finally { while (true); }",
};

test "terminate, closing the page and leaving it stop workers in any endless work" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for (endless) |code| {
        errdefer std.debug.print("in {s}\n", .{code});
        const text = try std.fmt.allocPrint(gpa, "const w = start(); await w.run(() => 1); w.postMessage([0, `(() => {{ postMessage([-1]); {s} }})`, []]); w.onmessage = null; await once(w, 'message'); await wait(5); {{}} ; self.w = w; return 1", .{code});
        defer gpa.free(text);
        try f.check(&.{.{ text, "1,done" }});
        try testing.expect(f.h.engine.threads.children.items.len == 1);
        _ = try f.h.eval("w.terminate()");
        try f.waitForNone();
        try f.check(&.{.{ text, "1,done" }});
        try f.open("/threads/");
        try f.waitForNone();
    }
    for (endless) |code| {
        const text = try std.fmt.allocPrint(gpa, "const w = start(); w.postMessage([0, `(() => {{ {s} }})`, []]); await wait(10); return 1", .{code});
        defer gpa.free(text);
        try f.check(&.{.{ text, "1,done" }});
    }
}

test "messages move buffers and ports between threads" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.check(&.{
        .{ "const w = start(), b = new Uint8Array([1, 2, 3]).buffer; const p = w.run((b) => { new Uint8Array(b)[0] = 9; return b; }, b); const back = await p; return [b.byteLength, b.detached, new Uint8Array(back).join(' ')]", "0,true,9 2 3,done" },
        .{ "const w = start(), a = new Uint32Array([7, 8]); const r = await w.run((x) => [x.a === x.b, x.a.length, x.m.get('k'), x.d.getTime(), x.r.source, x.n, String(x.e), x.big, 2 in x.h, x.self === x], Object.assign({}, (() => { const o = { a, b: a, m: new Map([['k', 5]]), d: new Date(3), r: /q/g, n: -0, e: new RangeError('no'), big: 12n ** 30n, h: [1, , , 4] }; o.self = o; return o; })())); return r.join(' ')", "true 2 5 3 q 0 RangeError: no 237376313799769806328950291431424 false false,done" },
        .{ "const w = start(), r = await w.run(async (x) => [await x.b.text(), x.b.type, x.f.name, x.f.lastModified, x.i.width, x.i.data[1]], { b: new Blob(['hey'], { type: 'a/b' }), f: new File(['f'], 'n.txt', { lastModified: 4 }), i: new ImageData(new Uint8ClampedArray([1, 2, 3, 4]), 1, 1) }); return r.join(' ')", "hey a/b n.txt 4 1 2,done" },
        .{ "const w = start(), c = new MessageChannel(); c.port1.postMessage('early'); await w.run((p) => { globalThis.p = p; p.onmessage = (e) => p.postMessage('got ' + e.data); }, c.port2); const a = await once(Object.assign(c.port1, { onmessage() {} }), 'message'); c.port1.postMessage('late'); const b = await once(c.port1, 'message'); return [a.data, b.data]", "got early,got late,done" },
        .{ "const one = start(), two = start(), c = new MessageChannel(); await one.run((p) => { p.onmessage = (e) => { e.ports[0].postMessage(e.data + 1); }; }, c.port1); return two.run((p) => { const c = new MessageChannel(); p.postMessage(41, [c.port2]); return new Promise((r) => (c.port1.onmessage = (e) => r(e.data))); }, c.port2)", "42,done" },
        .{ "const w = start(), c = new MessageChannel(), k = await w.run((p) => p, c.port1); c.port2.onmessage = () => {}; k.postMessage('back home'); return (await once(c.port2, 'message')).data", "back home,done" },
        .{ "const c = new MessageChannel(); c.port1.postMessage([1], []); c.port2.start(); const m = await once(c.port2, 'message'); c.port2.close(); c.port1.postMessage(2); return m.data", "1,done" },
        .{ "const w = start(), t = []; const bad = (f) => { try { f(); t.push('fine'); } catch (e) { t.push(e.name); } }; const b = new ArrayBuffer(8); b.transfer(); for (const x of [() => {}, Symbol(), window, document, new Promise(() => {}), new SharedArrayBuffer(8), b, new MessageChannel().port1, new WeakMap(), { get a() { throw new TypeError('x'); } }]) bad(() => w.postMessage(x)); return t.join(' ')", "DataCloneError DataCloneError DataCloneError DataCloneError DataCloneError DataCloneError DataCloneError DataCloneError DataCloneError TypeError,done" },
        .{ "const w = start(), b = new ArrayBuffer(8), t = []; try { w.postMessage([b, () => {}], [b]); } catch (e) { t.push(e.name, b.byteLength); } const c = new MessageChannel(); try { c.port1.postMessage(1, [c.port1]); } catch (e) { t.push(e.name); } return t", "DataCloneError,8,DataCloneError,done" },
        .{ "const c = new MessageChannel(); c.port1._other = null; const w = start(), forged = { [Symbol.toStringTag]: 'MessagePort', _queue: [], _other: null }; try { w.postMessage(forged, [forged]); return 'sent'; } catch (e) { return e.name; }", "sent,done" },
    });
}

test "a page and its workers share databases, caches and channels" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.check(&.{
        .{
            \\ const open = (n, v, up) => new Promise((ok, no) => { const r = indexedDB.open(n, v); r.onupgradeneeded = () => up?.(r.result); r.onsuccess = () => ok(r.result); r.onerror = () => no(r.error); });
            \\ const db = await open("shared", 1, (d) => d.createObjectStore("s", { autoIncrement: true }));
            \\ const add = async (db, n) => { for (let i = 0; i < n; i++) { const t = db.transaction("s", "readwrite"), s = t.objectStore("s"); s.get(1).onsuccess = (e) => s.put((e.target.result ?? 0) + 1, 1); s.add("x"); await once(t, "complete"); } };
            \\ const ws = [start(), start()];
            \\ const all = ws.map((w) => w.run(`async (n) => { const add = ${add}; const db = await promised(indexedDB.open("shared")); await add(db, n); globalThis.db = db; db.onversionchange = () => db.close(); }`, 30));
            \\ await Promise.all([add(db, 30), ...all]);
            \\ const s = db.transaction("s").objectStore("s"); const total = await promised(s.get(1)), count = await promised(s.count());
            \\ db.close(); const again = await open("shared", 2, (d) => d.createObjectStore("t")); again.close();
            \\ return [total, count, again.version, [...again.objectStoreNames].join("+")];
            ,
            "90,90,2,s+t,done",
        },
        .{
            \\ const w = start(); await w.run(async () => { globalThis.kept = await promised(indexedDB.open("shared")); });
            \\ const events = [], r = indexedDB.deleteDatabase("shared"); r.onblocked = () => events.push("blocked"); const end = once(r, "success").then(() => events.push("deleted"));
            \\ while (!events.length) await wait(1); await wait(20); events.push("waited"); await w.run(() => kept.close()); await end;
            \\ return [...events, (await w.run(() => indexedDB.databases())).length];
            ,
            "blocked,waited,deleted,0,done",
        },
        .{
            \\ const w = start(); await w.run(async () => { const db = await promised(indexedDB.open("held")); });
            \\ const r = indexedDB.deleteDatabase("held"); await once(r, "blocked"); w.terminate(); await once(r, "success"); return "freed";
            ,
            "freed,done",
        },
        .{
            \\ const fill = async (who, n) => { const c = await caches.open("c"); for (let i = 0; i < n; i++) await c.put("/" + who + i, new Response(who + i)); };
            \\ const ws = [start(), start()]; await Promise.all([fill("p", 20), ...ws.map((w, i) => w.run(String(fill), "w" + i, 20))]);
            \\ const c = await caches.open("c"), keys = await c.keys(); let right = 0; for (const k of keys) right += (await (await c.match(k)).text()) === new URL(k.url).pathname.slice(1);
            \\ await ws[0].run(async () => { const c = await caches.open("c"); await c.delete("/p0"); await caches.open("other"); });
            \\ return [keys.length, right, (await c.keys()).length, (await caches.keys()).join("+")];
            ,
            "60,60,59,c+other,done",
        },
        .{
            \\ const w = start(), own = new BroadcastChannel("b"), second = new BroadcastChannel("b"), got = []; own.onmessage = second.onmessage = (e) => got.push(e.data);
            \\ await w.run(() => { globalThis.c = new BroadcastChannel("b"); c.onmessage = (e) => c.postMessage(e.data + "!"); }); own.postMessage("hi"); while (got.length < 3) await wait(1); await w.run(() => c.close()); own.postMessage("bye"); await wait(20);
            \\ return got.sort().join(" ");
            ,
            "bye hi hi! hi!,done",
        },
    });
}

test "workers have limits and tell when they fail" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.h.engine.threads.shared.limits.threads = 3;
    f.h.engine.threads.shared.limits.memory = 90 << 20;
    f.h.engine.quiet = true;
    try f.check(&.{
        .{ "const w = [1, 2, 3, 4].map(() => start()); await once(w[3], 'error'); const r = await w[0].run(() => 5); w.forEach((x) => x.terminate()); return r", "5,done" },
    });
    try f.waitForNone();
    try f.check(&.{
        .{ "const w = start(); const r = await w.run(() => { const all = []; try { while (true) all.push(new Uint8Array(1 << 20).fill(1)); } catch (e) { const n = all.length; all.length = 0; return [e.name, n > 20 && n < 90]; } }); w.terminate(); return r", "RangeError,true,done" },
        .{ "const w = start(); const r = await w.run(() => { try { new WebAssembly.Memory({ initial: 4000 }); } catch (e) { return e.name; } }); w.terminate(); return r", "RangeError,done" },
        .{ "const w = start(); w.postMessage([0, '(() => { setTimeout(() => { throw new TypeError(`later`); }) })', []]); w.onmessage = null; const e = await once(w, 'error'); w.terminate(); return [e.message, e.filename.endsWith('eval.js')]", "Uncaught TypeError: later,true,done" },
        .{ "const w = start(); await w.run(() => { close(); }).catch(() => {}); return 1", "1,done" },
    });
    try f.waitForNone();
    try testing.expectEqual(0, f.h.engine.threads.shared.count.load(.monotonic));
}

test "workers can be made, used and ended in any order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.h.engine.quiet = true;
    try f.check(&.{.{
        \\ let seed = 7; const random = (n) => (seed = (seed * 48271) % 2147483647) % n;
        \\ const live = new Set(), bodies = ["while (true);", "postMessage([-1, new Uint8Array(1000)]);", "setInterval(() => postMessage([-1]), 0);", "new Worker('data:,setInterval(()=>postMessage(1),1)').onmessage = () => close();", "throw new Error('x');", "close();", "fetch('eval.js').then(() => postMessage([-1]));", "new BroadcastChannel('z').postMessage(1);", "indexedDB.open('z' + Math.random());"];
        \\ let made = 0, heard = 0; const c = new BroadcastChannel("z"); c.onmessage = () => heard++;
        \\ const first = start(); await first.run(() => { setInterval(() => postMessage([-1]), 1); }); await once(first, "message");
        \\ while (made < 40) {
        \\   if (live.size < 12 && random(2)) { const w = new Worker("eval.js"); made++; w.onmessage = () => heard++; w.onerror = () => {}; live.add(w); const m = new MessageChannel(); w.postMessage([0, `(() => { ${bodies[random(bodies.length)]} })`, []], [m.port1, new ArrayBuffer(random(5000))]); if (random(2)) m.port2.postMessage([new ArrayBuffer(10)]); }
        \\   else if (live.size) { const w = [...live][random(live.size)]; if (random(3)) { w.terminate(); live.delete(w); } else w.postMessage([1, "(() => 1)", []]); }
        \\   if (!random(4)) await wait(random(4));
        \\ }
        \\ for (const w of live) if (random(2)) w.terminate();
        \\ return made;
        ,
        "40,done",
    }});
    try f.open("/threads/");
    try f.waitForNone();
    try testing.expectEqual(0, f.h.engine.threads.shared.count.load(.monotonic));
}

test "a service worker answers the requests of workers on other threads" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.h.engine.quiet = true;
    try f.check(&.{
        .{
            \\ const reg = await navigator.serviceWorker.register("sw.js"); while (reg.active?.state !== "activated") await wait(1);
            \\ const ask = async () => { const r = await fetch("made", { method: "POST", body: "you" }), t = [r.status, r.headers.get("x-kind"), await r.text()]; t.push((await fetch("eval.js")).status, await fetch("broken").catch((e) => e.name)); return t.join(" "); };
            \\ const w = start(); const direct = await w.run(ask);
            \\ const nested = await w.run((code) => new Promise((r) => { const n = new Worker("eval.js"); n.onmessage = (e) => r(e.data[2]); n.postMessage([1, code, []]); }), `(${ask})`);
            \\ await reg.unregister(); return [direct, nested];
            ,
            "200 own made for POST you 200 TypeError,200 own made for POST you 200 TypeError,done",
        },
        .{
            \\ await caches.open("gone"); (await promised(indexedDB.open("gone"))).close(); const w = start(); const before = await w.run(async () => [await caches.has("gone"), (await indexedDB.databases()).length]);
            \\ await w.run(() => fetch("/count/clear").then((r) => r.text())); while (await caches.has("gone")) await wait(1);
            \\ return [before, (await indexedDB.databases()).length, await w.run(() => caches.has("gone"))];
            ,
            "true,1,0,false,done",
        },
    });
}

test "a worker that waits for a script can be stopped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var silent = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer silent.deinit(io);
    const code = try std.fmt.allocPrint(gpa, "const w = start(); w.postMessage([0, '(() => importScripts(`http://127.0.0.1:{d}/x.js`))', []]); await wait(150); w.terminate(); return 1", .{silent.socket.address.getPort()});
    defer gpa.free(code);
    try f.check(&.{.{ code, "1,done" }});
    try f.waitForNone();
}

test "damaged messages do no harm" {
    const serialize = @import("../serialize.zig");
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open("<p>x", 100, 100);
    const vm = h.engine.vm;
    h.engine.enter(page);
    const v = try vm.evaluate("var given = [new ArrayBuffer(16), new Map([[1, { a: [1, , 'x'] }]]), /a/g, 5n, new Error('e')]; given.push(new Uint8Array(given[0], 4, 8), given[0]); given", "test");
    const moved = [_]@import("../bind.zig").Value{try vm.get(v, .int(0))};
    const bytes = try serialize.encodeMessage(vm, gpa, v, .{ .buffers = &moved, .ports = &.{} });
    defer gpa.free(bytes);
    try testing.expect(try serialize.decodeMessage(vm, bytes, .{ .buffers = &moved, .ports = &.{} }) != null);
    try testing.expect(try serialize.decodeMessage(vm, bytes, .{ .buffers = &.{}, .ports = &.{} }) == null);
    var random: std.Random.DefaultPrng = .init(3);
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    for (0..20_000) |_| {
        @memcpy(copy, bytes);
        for (0..1 + random.random().uintLessThan(usize, 3)) |_| copy[random.random().uintLessThan(usize, copy.len)] = random.random().int(u8);
        _ = serialize.decodeMessage(vm, copy[0 .. copy.len - random.random().uintLessThan(usize, 3)], .{ .buffers = &moved, .ports = &.{} }) catch |err| if (err != error.JsException) return err;
    }
}
