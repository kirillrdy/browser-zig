const std = @import("std");
const platform = @import("../platform.zig");
const Canvas = @import("../Canvas.zig");
const Library = @import("../font/Library.zig");
const Page = @import("../Page.zig");
const geometry = @import("geometry.zig");
const Painter = @import("../paint.zig").Painter;
const keys = @import("../keys.zig");
const net = @import("../net.zig");
const serialize = @import("serialize.zig");
const Engine = @import("Engine.zig");
const Input = @import("input.zig");

const gpa = std.testing.allocator;
const io = platform.testing_io;

pub const Harness = struct {
    environ: std.process.Environ.Map,
    client: net.Pool,
    lib: *Library,
    engine: *Engine,
    input: Input,

    pub fn init() !*Harness {
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.environ = .init(gpa);
        errdefer h.environ.deinit();
        h.client = .init(gpa, io);
        h.lib = Library.init(gpa, io, &h.environ) catch return error.SkipZigTest;
        errdefer h.lib.deinit();
        h.engine = try .create(gpa, io, &h.client, h.lib, null);
        h.input = .{ .engine = h.engine };
        return h;
    }

    pub fn deinit(h: *Harness) void {
        h.input.deinit();
        h.engine.destroy();
        h.lib.deinit();
        h.client.deinit();
        h.environ.deinit();
        gpa.destroy(h);
    }

    pub fn open(h: *Harness, html: []const u8, width: f32, height: f32) !*Page {
        var url: std.ArrayList(u8) = .empty;
        defer url.deinit(gpa);
        try url.appendSlice(gpa, "data:text/html;charset=utf-8,");
        for (html) |c| if (std.ascii.isAlphanumeric(c)) try url.append(gpa, c) else try url.print(gpa, "%{X:0>2}", .{c});
        const page = try h.engine.open(url.items, .{ .width = width, .height = height });
        for (0..1000) |_| {
            try h.settle();
            if (page.loader.phase == .complete) return page;
        }
        return error.NeverLoaded;
    }

    pub fn load(h: *Harness, to: Engine.Destination) !void {
        const page = try h.engine.prepare(to, .{ .width = 400, .height = 300 });
        h.engine.show(page);
        for (0..1000) |_| {
            try h.settle();
            if (page.loader.phase == .complete) return;
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        return error.NeverLoaded;
    }

    fn playUntilEnd(h: *Harness) !void {
        for (0..2000) |_| {
            try h.engine.turn();
            if (std.mem.eql(u8, try h.eval("String(v.ended || v.error?.message)"), "true")) return h.settle();
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        std.debug.print("{s}\n", .{try h.eval("[log.join(), v.currentTime, v.readyState, v.error?.message].join(' ')")});
        return error.NeverEnded;
    }

    pub fn settle(h: *Harness) !void {
        for (0..4) |_| {
            try h.engine.turn();
            const wait = h.engine.timeout() orelse return;
            if (wait > 0) try io.sleep(.fromMilliseconds(@ceil(@min(wait, 20))), .awake);
        }
    }

    pub fn waitFor(h: *Harness, code: []const u8) !void {
        for (0..4000) |_| {
            try h.settle();
            if (std.mem.eql(u8, try h.eval(code), "done")) return;
            try io.sleep(.fromMilliseconds(2), .awake);
        }
    }

    /// Waits for a script to end its `log` with "done".
    fn waitForLog(h: *Harness) !void {
        try h.waitFor("String(log.at(-1))");
    }

    pub fn eval(h: *Harness, code: []const u8) ![]const u8 {
        h.engine.vm.enterNative();
        h.engine.enter(h.engine.top.?);
        const v = try h.engine.vm.evaluate(code, "test");
        return h.engine.describe(v, 0);
    }

    pub fn expect(h: *Harness, code: []const u8, wanted: []const u8) !void {
        errdefer std.debug.print("in {s}\n", .{code});
        try std.testing.expectEqualStrings(wanted, try h.eval(code));
    }

    fn expectFile(h: *Harness, code: []const u8, path: []const u8) !void {
        const wanted = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 18));
        defer gpa.free(wanted);
        try h.expect(code, wanted);
    }

    fn at(h: *Harness, id: []const u8) !void {
        var buf: [200]u8 = undefined;
        const text = try h.eval(try std.fmt.bufPrint(&buf, "log.length=0;mid('{s}')", .{id}));
        const x, const y = std.mem.cutScalar(u8, text, ',').?;
        try h.input.move(try std.fmt.parseFloat(f32, x), try std.fmt.parseFloat(f32, y));
    }

    fn click(h: *Harness, id: []const u8) !void {
        try h.at(id);
        try h.input.press(.left);
        try h.input.release(.left);
        h.input.last_click.at = -1000;
        try h.settle();
    }

    pub fn key(h: *Harness, code: u32) !void {
        _ = try h.input.key(code, true, false);
        _ = try h.input.key(code, false, false);
    }

    fn typed(h: *Harness, text: []const u8) !void {
        for (text) |c| for (2..60) |code| if (keys.character(@intCast(code), false) == c) try h.key(@intCast(code));
    }
};

const rects =
    \\<script>const rect=id=>{const r=document.getElementById(id).getBoundingClientRect();return [r.x,r.y,r.width,r.height].join()}</script>
    \\<style>body{margin:0;font:16px/20px sans-serif}pre{font:inherit;margin:0}</style>
;

test "margins collapse between siblings, through parents and through empty boxes" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<div id=a style="margin:10px 0"><div id=b style="margin:30px 0 5px;height:10px"></div></div>
        \\<div id=e style="margin:25px 0"></div>
        \\<div id=c style="margin-top:-5px;height:10px"></div>
        \\<div id=d style="margin-top:10px;border-top:1px solid;padding-bottom:1px"><div id=f style="margin:7px;height:3px"></div></div>
    , 400, 300);
    try h.expect("rect('a')", "0,30,400,10");
    try h.expect("rect('b')", "0,30,400,10");
    try h.expect("rect('c')", "0,60,400,10");
    try h.expect("rect('d')", "0,80,400,19");
    try h.expect("rect('f')", "7,88,386,3");
}

test "widths, box sizing and auto margins" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<div id=a style="width:50%;padding:5px;margin:0 auto;height:1px"></div>
        \\<div id=b style="width:100px;box-sizing:border-box;padding:10px;border:1px solid;margin-left:auto;height:40px"></div>
        \\<div id=c style="max-width:150px;margin:0 auto;height:1px"><div id=d style="width:10px;min-width:20%;height:1px"></div></div>
    , 400, 300);
    try h.expect("rect('a')", "95,0,210,11");
    try h.expect("rect('b')", "300,11,100,40");
    try h.expect("rect('c')", "125,51,150,1");
    try h.expect("rect('d')", "125,51,30,1");
}

test "inline content wraps, collapses space and mixes with blocks" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<div id=a>one<div id=b>two</div> three <span id=s> four</span></div>
        \\<div id=w style="width:1px">aa bb<b>cc</b> dd-ee</div>
        \\<pre id=p>x
        \\  y</pre>
        \\<div id=n>
        \\</div><div id=r>a<br><br>b<br></div>
    , 400, 300);
    try h.expect("rect('b')", "0,20,400,20");
    try h.expect("['a','w','p','n','r'].map(id=>document.getElementById(id).offsetHeight).join()", "60,80,40,0,60");
    try h.expect("document.getElementById('a').innerText", "one\ntwo\nthree four");
}

test "flex boxes grow, shrink, center and honor min-height" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<div style="display:flex;min-height:50px;align-items:center"><div id=a style="flex:1;height:10px"></div><div id=b style="flex:3;height:20px"></div></div>
        \\<div style="display:flex;flex-direction:column;min-height:100px"><div id=c style="flex:1"></div><div id=d style="height:20px"></div></div>
        \\<div style="display:grid;grid-template-columns:100px 1fr 2fr"><p id=e></p><p id=f></p><p id=g></p></div>
    , 400, 300);
    try h.expect("rect('a')", "0,20,100,10");
    try h.expect("rect('b')", "100,15,300,20");
    try h.expect("rect('c')", "0,50,400,80");
    try h.expect("rect('d')", "0,130,400,20");
    try h.expect("rect('f').split(',')[2]", "100");
    try h.expect("rect('g').split(',')[2]", "200");
}

test "layers, containers, line breaks and collapsed borders lay out like in Chromium" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<style>@layer low,high;@layer high{#a{width:30px}}@layer low{#a{width:20px!important;height:5px}#b{width:7px}}#b{height:5px;width:9px}
        \\@layer high{#a{width:40px!important}} :is(#c,::nope){height:6px}
        \\.box{container:side/inline-size;width:200px} .d{height:1px} @container side (min-width:150px){.d{height:8px}} @container (width>300px){.d{height:9px}}</style>
        \\<div id=a></div><div id=b></div><div id=c></div><div class=box><div id=d class=d></div></div>
        \\<div style="display:flex;width:200px"><div id=e style="flex:1 1 0;height:3px"></div><div style="width:50px"></div></div>
        \\<div id=f style="width:1px">i7-13700K</div><div id=g style="width:1px">(-9 x?y</div>
        \\<table style="border-collapse:collapse;width:100px"><tr><td id=t style="border:3px solid;padding:0;height:10px"></td><td id=u style="border:1px solid;padding:0"></td></tr></table>
        \\<div style="font-size:27.2px;line-height:1.45" id=h>x</div>
        \\<div style="font:600 16px / 1.5 sans-serif" id=i>x</div>
        \\<div style="width:fit-content" id=j><div style="width:33px;height:1px"></div></div>
        \\<div style="position:relative;display:flex;justify-content:center;width:100px;height:20px"><div id=k style="position:absolute;width:10px;height:5px"></div></div>
    , 1000, 300);
    try h.expect("rect('a')", "0,0,20,5");
    try h.expect("rect('b')", "0,5,9,5");
    try h.expect("rect('c')", "0,10,1000,6");
    try h.expect("rect('d')", "0,16,200,8");
    try h.expect("rect('e')", "0,24,150,3");
    try h.expect("rect('f')", "0,27,1,40");
    try h.expect("rect('g')", "0,67,1,60");
    try h.expect("rect('h')", "0,143,1000,39.4375");
    try h.expect("rect('i')", "0,182.4375,1000,24");
    try h.expect("rect('j')", "0,206.4375,33,1");
    try h.expect("rect('k')", "45,207.4375,10,5");
    try h.expect("rect('t')", "1.5,128.5,58.796875,13");
    try h.expect("rect('u')", "60.296875,128.5,39.203125,13");
}

test "rounded boxes clip their content and borders meet at an angle" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open("<!doctype html>" ++ rects ++
        \\<div style="width:20px;height:20px;border-radius:50%;overflow:hidden"><div style="height:20px;background:#000"></div></div>
        \\<div style="width:0;border:10px solid transparent;border-top-color:#000"></div>
    , 20, 40);
    var pixels: [20 * 40]u32 = @splat(0xFFFFFFFF);
    var canvas: Canvas = .init(&pixels, 20, 40);
    var painter: Painter = .{ .canvas = &canvas, .lib = h.lib, .scale = 1 };
    try painter.document(page.tree);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[0]);
    try std.testing.expectEqual(0xFF000000, pixels[10 * 20 + 10]);
    try std.testing.expectEqual(0xFF000000, pixels[21 * 20 + 10]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[28 * 20 + 1]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[35 * 20 + 10]);
}

test "SVG gradients and masks" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open("<!doctype html>" ++ rects ++
        \\<style>:root{--c:#00f}</style><svg width=20 height=20 style="display:block"><defs>
        \\<linearGradient id=g x1=0 x2=0 y1=1 y2=0><stop offset=50% stop-color=var(--c)></stop><stop offset=50% stop-color=red></stop></linearGradient>
        \\<mask id=m x=0 y=0 width=20 height=20><rect width=10 height=20 fill=#fff></rect></mask>
        \\<mask id=l><rect width=20 height=20 fill=#fff mask=url(#l)></rect></mask></defs>
        \\<rect width=20 height=20 style="fill:url(#g);mask:url(#m)"></rect><rect width=0 height=5 fill=url(#none) mask=url(#l)></rect></svg>
    , 20, 20);
    var pixels: [20 * 20]u32 = @splat(0xFFFFFFFF);
    var canvas: Canvas = .init(&pixels, 20, 20);
    var painter: Painter = .{ .canvas = &canvas, .lib = h.lib, .scale = 1 };
    try painter.document(page.tree);
    try std.testing.expectEqual(0xFFFF0000, pixels[2 * 20 + 5]);
    try std.testing.expectEqual(0xFF0000FF, pixels[17 * 20 + 5]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[2 * 20 + 15]);
    try h.expect("[CSS.supports('mask', 'url(#m)'), CSS.supports('mask', 'url(a.png)')].join()", "true,false");
}

test "grid percentages include the gaps, and images share the baseline of their line" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<style>body{font:14px/21px sans-serif}</style><div style="display:grid;grid-template-columns:auto 0 minmax(0,calc(100% - 56px));grid-gap:16px;width:400px">
        \\<div id=a style="width:40px;height:9px"></div><div id=b style="grid-column:2/span 2"></div></div>
        \\<div id=c><div style="display:inline-block"><img style="vertical-align:middle;width:60px;height:60px"></div></div>
    , 400, 300);
    try h.expect("rect('b')", "56,0,344,9");
    try h.expect("rect('c')", "0,9,400,60");
}

test "styles and layout follow changes to the document" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html>" ++ rects ++
        \\<style>.on .x{height:30px}.x{height:10px}.x::before{content:"a"}#t:empty{height:7px}</style>
        \\<section id=s><div class=x id=x></div></section><div id=t></div><div id=u>u</div>
    , 400, 300);
    try h.expect("rect('u')", "0,17,400,20");
    try h.expect("s.className='on';rect('u')", "0,37,400,20");
    try h.expect("t.textContent='now';rect('u')", "0,50,400,20");
    try h.expect("s.remove();rect('u')", "0,20,400,20");
    try h.expect("document.getElementById('s')+','+typeof x", "null,undefined");
    try h.expect("const y=t;y.id='x';x===y", "true");
}

test "a script reused by another page sees that page's globals" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<script>let mine=1</script>", 100, 100);
    const code = try h.engine.vm.compileScript("var seen=(function(){return document})();seen===window.document", .{});
    _ = try h.engine.vm.root(.cell(code));
    try std.testing.expect(try h.engine.vm.runCode(code, h.engine.vm.realm.this) == .true);
    _ = try h.open("<p>two", 100, 100);
    h.engine.vm.enterNative();
    h.engine.enter(h.engine.top.?);
    try std.testing.expect(try h.engine.vm.runCode(code, h.engine.vm.realm.this) == .true);
}

test "a listener added with once runs once, even as the only listener" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 400, 300);
    try h.expect(
        \\var log = [], t = new EventTarget();
        \\t.addEventListener("a", () => log.push("only"), { once: true });
        \\t.dispatchEvent(new Event("a"));
        \\t.dispatchEvent(new Event("a"));
        \\t.addEventListener("a", () => log.push("first"), { once: true });
        \\t.addEventListener("a", () => log.push("second"));
        \\t.dispatchEvent(new Event("a"));
        \\t.dispatchEvent(new Event("a"));
        \\log.join()
    , "only,first,second,second");
}

test "atob decodes padded, unpadded and spaced base64" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 400, 300);
    try h.expect("[atob('YWI='), atob('YWI'), atob(' YW\\nJj '), atob('/w==').charCodeAt(0), (() => { try { atob('Y') } catch (e) { return e.name } })()].join()", "ab,ab,abc,255,InvalidCharacterError");
}

test "a function can use more than 65536 properties" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 400, 300);
    try h.expect(
        \\const reads = new Function("o", "o.wrong = 0;" + "o.n;".repeat(70000) + "o.right = o.n + 1; const p = { last: o.right }; const { last } = p; return [o.wrong, o.right, p.last, last].join()");
        \\reads({ n: 1 }) + ";" + reads({ n: 5 })
    , "0,2,2,2;0,6,6,6");
}

test "call and apply run functions directly, and errors pass through them" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 300, 200);
    try h.expect("(function () { 'use strict'; return [this, arguments.length, ...arguments].join() }).call(1, 2, 3)", "1,2,2,3");
    try h.expect("(function () { 'use strict'; return String(this) + arguments.length }).call()", "undefined0");
    try h.expect("(function () { return this === window }).call(null)", "true");
    try h.expect("(function () { return typeof this }).apply(5)", "object");
    try h.expect("(function (a, b) { return a + b }).apply(null, [1, 2, 3])", "3");
    try h.expect("(function (a, b) { return String(b) }).apply(null, [1, , 3])", "undefined");
    try h.expect("(function (a, b) { return a + b }).apply(null, { length: 2, 0: 4, 1: 5 })", "9");
    try h.expect("(function () { return (function () { arguments[0] = 9; return [...arguments].join() }).apply(null, arguments) + arguments[0] })(1, 2)", "9,21");
    try h.expect("(function () { arguments.length = 1; return (function () { return arguments.length }).apply(null, arguments) })(1, 2)", "1");
    try h.expect("(function (...r) { return r.length }).apply(null, Array.from({ length: 1000 }, (_, i) => i))", "1000");
    try h.expect("try { (function () {}).apply(null, 1) } catch (e) { e.name }", "TypeError");
    try h.expect("try { (class {}).call({}) } catch (e) { e.name }", "TypeError");
    try h.expect("try { (class {}).apply({}, []) } catch (e) { e.name }", "TypeError");
    try h.expect("Function.prototype.call.call(function () { return this.x }, { x: 7 })", "7");
    try h.expect("(function* (a) { yield a }).apply(null, [3]).next().value", "3");
    try h.expect("Math.max.apply(null, [1, 5, 2]) + Math.max.call(null, 1, 6)", "11");
    try h.expect("let deep = 0; function f() { deep++; f.apply(this, arguments) } try { f(1, 2) } catch (e) { e.name + (deep > 100) }", "RangeErrortrue");
    try h.expect("let n = 0; for (let i = 0; i < 100000; i++) try { (function (a) { if (a % 2) throw a; n++ }).apply(null, [i]) } catch { n += 2 } n", "150000");
}

test "looking up properties by name notices changes" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 300, 200);
    _ = try h.eval("var get = (o, k) => o[k]; var P = { a: 1 }; var o = Object.create(P); get(o, 'a'); get(o, 'a')");
    try h.expect("P.a = 2; get(o, 'a')", "2");
    try h.expect("Object.defineProperty(P, 'a', { get() { return this === o }, configurable: true }); get(o, 'a')", "true");
    try h.expect("o.a = 1; Object.defineProperty(o, 'a', { value: 5, configurable: true }); get(o, 'a')", "5");
    try h.expect("delete o.a; delete P.a; String(get(o, 'a'))", "undefined");
    try h.expect("Object.prototype.a = 8; const r = get(o, 'a'); delete Object.prototype.a; r + String(get(o, 'a'))", "8undefined");
    try h.expect("var d = { x: 1, y: 2, z: 3 }; delete d.x; get(d, 'y'); delete d.y; d.w = 4; String([get(d, 'y'), get(d, 'z'), get(d, 'w')])", ",3,4");
    try h.expect("var s = new String('abc'), l = Object.create(Array.prototype); l.length; [get(s, 'length'), get('ab', 'length'), get(l, 'length'), get([1, 2], 'length'), get(Object.create(s), 'length'), get(s, '1')].join()", "3,2,0,2,3,b");
    try h.expect("var f = function () {}, g = () => 0; [get(f, 'prototype') === f.prototype, get(function () {}, 'prototype') !== get(function () {}, 'prototype'), get(g, 'prototype')].join()", "true,true,");
    try h.expect("['0', '7', '10', '01', '-1', 'x1', ''].map((k, i) => { const q = []; q[k] = 1; return q.length }).join()", "1,8,11,0,0,0,0");
    try h.expect("function two(a, b) {} const t = (a) => a; async function u() {} function* v() {} [two, t, u, v].map(f => Object.getOwnPropertyNames(f).join('/') + f.length + f.name).join()", "length/name/prototype2two,length/name1t,length/name0u,length/name/prototype0v");
    try h.expect("const it = [1][Symbol.iterator](); JSON.stringify([it.next(), it.next()])", "[{\"value\":1,\"done\":false},{\"done\":true}]");
}

test "node interfaces without nodes still have prototypes" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 400, 300);
    try h.expect("['Text', 'Comment', 'CDATASection', 'ProcessingInstruction'].every(n => window[n].prototype instanceof CharacterData)", "true");
}

test "unhandledrejection fires once per promise, even when its listener rejects another" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<script>var log=[];addEventListener('unhandledrejection',e=>{e.preventDefault();log.push(e.reason);if(e.reason<3)Promise.reject(e.reason+1)});Promise.reject(1);Promise.reject(9)</script>", 400, 300);
    try h.settle();
    try h.expect("log.sort().join()", "1,2,3,9");
}

test "mouse and keyboard reach the page" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open(
        \\<!doctype html><style>body{margin:0;font:16px sans-serif}#h:hover{color:red}</style>
        \\<form id=f><input id=a value="hello world"><input id=b type=checkbox><select id=s><option>one<option>two<option>three</select><button id=go>Go</button></form>
        \\<p id=h>Some text to select here</p><div id=e contenteditable>edit me</div><textarea id=t rows=3></textarea>
        \\<div id=sc style="height:50px;overflow:auto"><div style="height:500px">tall</div></div><input id=r type=range>
        \\<iframe id=fr srcdoc="<body style='margin:0'><button id=x onclick='this.textContent=&quot;hit&quot;'>in frame</button>" style="border:2px solid;width:200px;height:60px"></iframe>
        \\<div style="height:3000px"></div>
        \\<script>window.log=[];for(const t of ['mousedown','mouseup','click','input','change','submit','keydown','keypress','keyup','focusin'])
        \\document.addEventListener(t,e=>{log.push(t+':'+(e.target.id||e.target.nodeName)+(e.key?'='+e.key:''));if(t=='submit')e.preventDefault()});
        \\window.mid=q=>{const r=document.getElementById(q).getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2].join()}</script>
    , 800, 600);
    const in = &h.input;
    try h.click("a");
    try h.expect("log.join(' ')", "mousedown:a focusin:a mouseup:a click:a");
    try h.key(keys.end);
    try h.typed("x1");
    try h.expect("a.value", "hello worldx1");
    try h.expect("log.slice(-4).join(' ')", "keydown:a=1 keypress:a=1 input:a keyup:a=1");
    in.modifiers.shift = true;
    try h.key(keys.left);
    try h.key(keys.left);
    in.modifiers.shift = false;
    try h.expect("a.selectionStart+','+a.selectionEnd", "11,13");
    try h.key(keys.backspace);
    try h.expect("a.value", "hello world");
    in.modifiers.ctrl = true;
    try h.typed("ac");
    in.modifiers.ctrl = false;
    _ = try h.eval("log.length=0");
    try h.key(keys.enter);
    try h.expect("log.join(' ')", "keydown:a=Enter keypress:a=Enter click:go submit:f keyup:a=Enter");
    try h.key(keys.tab);
    try h.expect("document.activeElement.id", "b");
    try h.key(keys.space);
    try h.expect("b.checked", "true");
    try h.click("b");
    try h.expect("b.checked+' '+log.join(' ')", "false mousedown:b mouseup:b click:b input:b change:b");
    try h.click("s");
    const list = try Input.options(h.engine.scratch.allocator(), in.menu.?);
    try in.choose(list[2]);
    try h.expect("s.value+' '+log.slice(-2).join(' ')", "three input:s change:s");
    try h.key(keys.up);
    try h.expect("s.value", "two");
    try h.click("t");
    in.modifiers.ctrl = true;
    try h.typed("v");
    in.modifiers.ctrl = false;
    try h.key(keys.enter);
    try h.typed("ab");
    try h.key(keys.up);
    try h.typed("z");
    try h.expect("JSON.stringify(t.value)", "\"hezllo world\\nab\"");
    try h.click("e");
    try h.key(keys.end);
    try h.typed("q");
    try h.key(keys.home);
    try h.key(keys.delete);
    try h.expect("e.textContent", "dit meq");
    try h.at("h");
    try h.expect("getComputedStyle(h).color", "rgb(255, 0, 0)");
    const p = in.position.?;
    try in.move(0, p[1]);
    try in.press(.left);
    try in.move(500, p[1]);
    try in.release(.left);
    try h.expect("getSelection().toString()", "Some text to select here");
    try h.at("sc");
    try in.wheel(0, 60);
    try h.expect("sc.scrollTop+' '+scrollY", "60 0");
    try h.at("r");
    try in.press(.left);
    try in.move(in.position.?[0] + 500, in.position.?[1]);
    try in.release(.left);
    try h.expect("r.value", "100");
    _ = try h.eval("const middle=mid;mid=q=>{const k=fr.getBoundingClientRect();return [k.x+12,k.y+12].join()}");
    try h.click("fr");
    try h.expect("fr.contentDocument.getElementById('x').textContent+' '+document.activeElement.id", "hit fr");
    _ = try h.eval("mid=middle");
    try h.at("h");
    try in.wheel(0, 100);
    try std.testing.expectEqual(100, page.scroll[1]);
}

const wasm_module = "AGFzbQEAAAABIQZgAn9+An5/YAF/AX9gAX4BfmACf34BfmACf38Bf2AAAAIYAgNlbnYEbm90ZQABA2VudgRiYXNlA38AAwwLAAIBAQEBAQEDBAUEBAFwAAQFBAEBAQMGBgF/AUEACwdkDgZtZW1vcnkCAAV0YWJsZQEABWNvdW50AwEEc3dhcAABA2ZhYwACA3N1bQADA29sZAAEBHBpY2sABQRyZWFkAAYEZ3JvdwAHBHRlbGwACAVhcHBseQAJA2RpdgAKBGRlZXAACwkJAQBBAAsDAgEACpcBCwYAIAEgAAsVACAAUAR+QgEFIAAgAEIBfRACfgsLGQEBfwNAIAEgAGohASAAQQFrIgANAAsgAQsOACAAQQchACAAQQpsagsbAAJ/An8Cf0HkACAADgIAAQILQQFqC0EKagsLBwAgACwACAsGACAAQAALDQAjASMAaiQBIAAQAAsJACABIAARAgALBwAgACABbQsEABALCwsLAQBBCAsFaGVsbG8=";

test "WebAssembly modules compile, link and run" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 400, 300);
    try h.expect("var bytes = Uint8Array.from(atob('" ++ wasm_module ++
        \\'), c => c.charCodeAt(0));
        \\var told = [], module = new WebAssembly.Module(bytes);
        \\var env = { base: 5, note(x) { told.push(x); if (x < 0) throw new Error("no " + x); return x * 2; } };
        \\var w = new WebAssembly.Instance(module, { env }).exports;
        \\var fails = f => { try { return "fine " + f(); } catch (e) { return e.name + ": " + e.message; } };
        \\WebAssembly.Module.imports(module).map(i => i.module + "." + i.name + " " + i.kind).join()
    , "env.note function,env.base global");
    try h.expect("[w.swap(1, 2n), w.fac(20n), w.fac(21n), w.sum(1000), w.old(3), w.pick(0), w.pick(1), w.pick(9)].join()", "2,1,2432902008176640000,-4249290049419214848,500500,73,111,110,100");
    try h.expect("[w.tell(4), w.count.value, fails(() => w.tell(-1)), w.count.value, told].join()", "8,5,Error: no -1,10,4,-1");
    try h.expect("[w.apply(0, 5n), fails(() => w.apply(1, 5n)), fails(() => w.apply(3, 5n)), fails(() => w.apply(4, 5n))].join()", "120,RuntimeError: null function or function signature mismatch,RuntimeError: null function or function signature mismatch,RuntimeError: table index is out of bounds");
    try h.expect("[fails(() => w.div(1, 0)), fails(() => w.div(-2147483648, -1)), fails(w.deep), w.div(-7, 2)].join()", "RuntimeError: divide by zero,RuntimeError: divide result unrepresentable,RangeError: Maximum call stack size exceeded,-3");
    try h.expect("w.table.get(0) === w.fac && w.table.get(3) === null && (w.table.set(3, w.fac), w.apply(3, 3n))", "6");
    try h.expect("[fails(() => new WebAssembly.Instance(module, {})), fails(() => new WebAssembly.Instance(module, { env: { note: 1 } }))].map(m => m.split(':')[0]).join()", "TypeError,LinkError");
}

test "growing a WebAssembly memory detaches its buffer" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 400, 300);
    try h.expect("var w = new WebAssembly.Instance(new WebAssembly.Module(Uint8Array.from(atob('" ++ wasm_module ++
        \\'), c => c.charCodeAt(0))), { env: { base: 1, note: x => x } }).exports;
        \\var old = new Uint8Array(w.memory.buffer, 8, 5), text = String.fromCharCode(...old);
        \\old[0] = 200;
        \\[text, w.read(0), w.memory.buffer === w.memory.buffer, w.grow(1), old.length, old[0], old.slice === undefined, w.read(0), w.memory.buffer.byteLength].join()
    , "hello,-56,true,1,0,,false,-56,131072");
    try h.expect("[w.grow(2), w.memory.grow(1), w.grow(1), w.read(3 * 65536 - 9), (() => { try { w.read(3 * 65536 - 8) } catch (e) { return e instanceof WebAssembly.RuntimeError && e.message } })()].join()", "-1,2,-1,0,memory access out of bounds");
    h.engine.vm.collect();
    try h.expect("String.fromCharCode(...new Uint8Array(w.memory.buffer, 9, 4)) + (() => { try { w.memory.buffer.transfer() } catch (e) { return e.name } })()", "elloTypeError");
}

test "WebAssembly can be streamed from a response of the right type" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<script>var log = [], bytes = Uint8Array.from(atob('" ++ wasm_module ++
        \\'), c => c.charCodeAt(0)), env = { base: 1, note: x => x };
        \\const get = type => fetch(URL.createObjectURL(new Blob([bytes], { type })));
        \\WebAssembly.instantiateStreaming(get("application/wasm"), { env }).then(r => log.push(r.instance.exports.sum(4)));
        \\WebAssembly.instantiateStreaming(get("text/plain"), { env }).catch(e => log.push(e.name));
        \\WebAssembly.compile(bytes.subarray(1)).catch(e => log.push(e.name));</script>
    , 400, 300);
    for (0..20) |_| try h.settle();
    try h.expect("log.sort().join()", "10,CompileError,TypeError");
}

test "damaged WebAssembly modules are refused or compile" {
    const Module = @import("../wasm/Module.zig");
    var types: @import("../wasm/Types.zig") = .{ .gpa = gpa };
    defer types.deinit();
    var original: [wasm_module.len / 4 * 3]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const bytes = original[0..try decoder.calcSizeForSlice(wasm_module)];
    try decoder.decode(bytes, wasm_module);
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var damaged: [original.len]u8 = undefined;
    var compiled: usize = 0;
    for (0..20_000) |_| {
        const copy = damaged[0..if (r.uintLessThan(u32, 4) == 0) r.uintAtMost(usize, bytes.len) else bytes.len];
        @memcpy(copy, bytes[0..copy.len]);
        for (0..r.uintLessThan(usize, 4)) |_| if (copy.len > 8) {
            copy[r.intRangeLessThan(usize, 8, copy.len)] = r.int(u8);
        };
        var failure: @import("../wasm/Reader.zig").Failure = .{};
        var m = Module.parse(gpa, &types, copy, &failure) catch |err| {
            try std.testing.expect(err == error.Invalid and failure.message.len > 0);
            continue;
        };
        m.deinit();
        compiled += 1;
    }
    try std.testing.expect(compiled > 1000);
}

test "media elements report formats that they cannot play" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<audio id=a src="x.mp3"></audio><video id=v muted loop></video><script>var log = [];
        \\a.addEventListener("error", () => log.push("error " + a.error.code));
        \\a.load(); a.play().catch(e => log.push(e.name));
        \\v.load(); v.pause(); v.addEventListener("volumechange", () => log.push("volume " + v.volume)); v.volume = 0.5;
        \\try { v.volume = 2 } catch (e) { log.push(e.name) }</script>
    , 400, 300);
    try h.settle();
    try h.expect("log.sort().join()", "IndexSizeError,NotSupportedError,error 4,volume 0.5");
    try h.expect("[a.canPlayType('audio/mpeg') === '', a.paused, a.duration, a.networkState, v.networkState, v.muted, v.loop, v.error, v.buffered.length, new Audio('y.mp3').getAttribute('src')].join()", "true,false,NaN,3,0,true,true,,0,y.mp3");
}

const clip = "const clip = Uint8Array.from(atob('" ++ encoded_clip ++ "'), c => c.charCodeAt(0));";
const encoded_clip = blk: {
    @setEvalBranchQuota(1_000_000);
    const file = @embedFile("../media/test.webm");
    var out: [std.base64.standard.Encoder.calcSize(file.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, file);
    const text = out;
    break :blk &text;
};

test "a video plays from a file" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open("<!doctype html>" ++ rects ++ "<video id=v></video><script>var log = [];" ++ clip ++
        \\for (const n of ["loadedmetadata", "loadeddata", "canplaythrough", "play", "playing", "seeking", "seeked", "pause", "ended", "error"]) v.addEventListener(n, () => log.push(n));
        \\v.src = URL.createObjectURL(new Blob([clip], { type: "video/webm" }));
        \\v.addEventListener("canplaythrough", () => { v.currentTime = 0.65; v.playbackRate = 2; v.play().then(() => log.push("resolved")); }, { once: true });</script>
    , 400, 300);
    try h.playUntilEnd();
    try h.expect("log.join()", "loadedmetadata,loadeddata,canplaythrough,seeking,play,seeked,playing,resolved,canplaythrough,pause,ended");
    try h.expect("[v.videoWidth, v.videoHeight, v.paused, v.currentTime === v.duration, v.duration > 0.9 && v.duration < 1.1, v.played.start(0)].join()", "96,64,true,true,true,0.65");
    try h.expect("rect('v')", "0,0,96,64");

    try expectPlayed(h, page);
}

fn expectPlayed(h: *Harness, page: *Page) !void {
    try page.ensureLayout();
    const pixels = try gpa.alloc(u32, 96 * 64);
    defer gpa.free(pixels);
    var canvas: Canvas = .init(pixels, 96, 64);
    var painter: Painter = .{ .canvas = &canvas, .lib = h.lib, .scale = 1 };
    try painter.document(page.tree);
    try std.testing.expect(pixels[60 * 96 + 4] & 0xF0F0F0 == 0);
}

test "a video plays what a script appends" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html><video id=v muted autoplay></video><script>var log = [];" ++ clip ++
        \\const types = ['video/webm; codecs="vp9,opus"', 'video/webm; codecs="vp09.00.10.08"', 'audio/webm; codecs="opus"', 'video/webm; codecs="vp09.02.10.10"', 'video/mp4; codecs="avc1.4d401f"', 'video/webm; codecs="vp9"; width=99999'];
        \\log.push(types.map(t => +MediaSource.isTypeSupported(t)).join(""));
        \\const s = new MediaSource(); v.src = URL.createObjectURL(s);
        \\for (const n of ["loadedmetadata", "playing", "ended", "error"]) v.addEventListener(n, () => log.push(n));
        \\s.addEventListener("sourceopen", async () => {
        \\  const b = s.addSourceBuffer(types[0]);
        \\  const add = (d) => new Promise(r => { b.addEventListener("updateend", r, { once: true }); b.appendBuffer(d); });
        \\  for (let i = 0; i < clip.length; i += 1000) await add(clip.subarray(i, i + 1000));
        \\  try { b.appendBuffer(clip); s.endOfStream(); } catch (e) { log.push(e.name); }
        \\  await new Promise(r => b.addEventListener("updateend", r, { once: true }));
        \\  b.remove(0.5, 1); await new Promise(r => b.addEventListener("updateend", r, { once: true }));
        \\  log.push(b.buffered.length + " " + Math.round(b.buffered.end(0) * 10)); await add(clip);
        \\  s.endOfStream(); log.push(s.readyState + " " + b.buffered.length);
        \\}, { once: true });</script>
    , 400, 300);
    try h.playUntilEnd();
    try h.expect("log.filter(x => x !== 'loadedmetadata' && x !== 'playing').join()", "111010,InvalidStateError,1 5,ended 1,ended");
    try h.expect("v.getVideoPlaybackQuality().totalVideoFrames >= 9", "true");
}

fn base64Alloc(a: std.mem.Allocator, data: []const u8) ![]u8 {
    const out = try a.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    _ = std.base64.standard.Encoder.encode(out, data);
    return out;
}

test "a video plays from an MP4 file" {
    const Mp4 = @import("../media/Mp4.zig");
    for ([_]bool{ false, true }) |mdat_first| {
        const bytes = try Mp4.buildTestMp4(gpa, mdat_first);
        defer gpa.free(bytes);
        const encoded = try base64Alloc(gpa, bytes);
        defer gpa.free(encoded);

        const html = try std.fmt.allocPrint(gpa,
            \\<!doctype html>{s}<video id=v></video><script>var log = [];
            \\const mp4 = Uint8Array.from(atob('{s}'), c => c.charCodeAt(0));
            \\for (const n of ["loadedmetadata", "loadeddata", "canplaythrough", "play", "playing", "seeking", "seeked", "pause", "ended", "error"]) v.addEventListener(n, () => log.push(n));
            \\const s1 = document.createElement("source"); s1.type = "video/mp4"; s1.src = URL.createObjectURL(new Blob([new Uint8Array([0, 0, 0, 8, 102, 116, 121, 112])], {{ type: "video/mp4" }}));
            \\s1.addEventListener("error", () => log.push("source-fallback"));
            \\const s2 = document.createElement("source"); s2.type = 'video/mp4; codecs="vp09.00.10.08, opus"'; s2.src = URL.createObjectURL(new Blob([mp4], {{ type: "video/mp4" }}));
            \\v.append(s1, s2);
            \\v.addEventListener("canplaythrough", () => {{ v.currentTime = 0.65; v.playbackRate = 2; v.play().then(() => log.push("resolved")); }}, {{ once: true }});</script>
        , .{ rects, encoded });
        defer gpa.free(html);

        const h = try Harness.init();
        defer h.deinit();
        const page = try h.open(html, 400, 300);
        try h.playUntilEnd();
        try h.expect("log.join()", "source-fallback,loadedmetadata,loadeddata,canplaythrough,seeking,play,seeked,playing,resolved,canplaythrough,pause,ended");
        try h.expect("[v.videoWidth, v.videoHeight, v.paused, v.currentTime === v.duration, v.duration > 0.9 && v.duration < 1.1, v.played.start(0)].join()", "96,64,true,true,true,0.65");
        try h.expect("rect('v')", "0,0,96,64");

        try expectPlayed(h, page);
    }
}

test "H.264 and AAC play, and the controls work" {
    const encoded = try base64Alloc(gpa, @embedFile("../media/test.mp4"));
    defer gpa.free(encoded);
    const html = try std.fmt.allocPrint(gpa,
        \\<!doctype html>{s}<video id=v controls style="width:400px;height:200px"></video><script>var log = [];
        \\for (const n of ["canplaythrough", "play", "pause", "ended", "error", "volumechange", "seeked"]) v.addEventListener(n, () => log.push(n));
        \\v.src = URL.createObjectURL(new Blob([Uint8Array.from(atob('{s}'), c => c.charCodeAt(0))], {{ type: "video/mp4" }}));</script>
    , .{ rects, encoded });
    defer gpa.free(html);
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(html, 400, 300);
    for (0..500) |_| {
        try h.settle();
        if (std.mem.eql(u8, try h.eval("log.join()"), "canplaythrough")) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try h.expect("[log.join(), v.videoWidth, v.videoHeight, Math.round(v.duration * 10), v.canPlayType('video/mp4; codecs=\"avc1.64000a, mp4a.40.2\"')].join()", "canplaythrough,96,64,10,probably");
    const press = struct {
        fn press(at: *Harness, x: f32, y: f32) !void {
            _ = try at.eval("log.length = 0");
            try at.input.move(x, y);
            try at.input.press(.left);
            try at.input.release(.left);
            at.input.last_click.at = -1000;
            try at.settle();
        }
    }.press;
    try press(h, 24, 153);
    try h.expect("log[0] + v.paused", "playfalse");
    try press(h, 200, 60);
    try h.expect("log.join() + v.paused", "pausetrue");
    try press(h, 280, 153);
    try h.expect("log.join() + v.muted", "volumechangetrue");
    try press(h, 200, 179);
    try h.expect("Math.round(v.currentTime * 10)", "5");
    try h.key(keys.left);
    try h.expect("v.currentTime", "0");
    try h.key(keys.space);
    try h.expect("v.paused", "false");
    try h.playUntilEnd();
    try h.expect("log.at(-1) + v.error", "endednull");
}

test "a video plays fragmented MP4 via MediaSource" {
    const Mp4 = @import("../media/Mp4.zig");
    const bytes = try Mp4.buildTestFmp4(gpa);
    defer gpa.free(bytes);
    const encoded = try base64Alloc(gpa, bytes);
    defer gpa.free(encoded);

    const html = try std.fmt.allocPrint(gpa,
        \\<!doctype html><video id=v muted autoplay></video><script>var log = [];{s}
        \\const fmp4 = Uint8Array.from(atob('{s}'), c => c.charCodeAt(0));
        \\const mseTypes = ['video/mp4; codecs="vp09.00.10.08, opus"', 'audio/mp4; codecs="opus"', 'video/mp4; codecs="vp9"', 'video/mp4', 'video/mp4; codecs="avc1.4d401f"', 'audio/mp4; codecs="mp4a.40.2"', 'video/mp4; codecs="vp09.02.10.10"', 'audio/mp4; codecs="vp09.00.10.08"'];
        \\log.push(mseTypes.map(t => +MediaSource.isTypeSupported(t)).join(""));
        \\log.push([v.canPlayType('video/mp4'), v.canPlayType('video/mp4; codecs="vp09.00.10.08"'), v.canPlayType('video/mp4; codecs="avc1.4d401f"')].join("|"));
        \\navigator.mediaCapabilities.decodingInfo({{ type: "media-source", video: {{ contentType: 'video/mp4; codecs="vp09.00.10.08"', width: 1280, height: 720, framerate: 30 }} }}).then(r => log.push("cap:" + (+r.supported) + (+r.smooth)));
        \\const s = new MediaSource(); v.src = URL.createObjectURL(s);
        \\for (const n of ["ended", "error"]) v.addEventListener(n, () => log.push(n));
        \\s.addEventListener("sourceopen", async () => {{
        \\  const b = s.addSourceBuffer(mseTypes[0]);
        \\  const add = (d) => new Promise(r => {{ b.addEventListener("updateend", r, {{ once: true }}); b.appendBuffer(d); }});
        \\  for (let i = 0; i < fmp4.length; i += 1000) await add(fmp4.subarray(i, i + 1000));
        \\  b.changeType('video/webm; codecs="vp9,opus"');
        \\  b.timestampOffset = 1;
        \\  await add(clip);
        \\  s.endOfStream();
        \\  log.push(s.readyState + " " + Math.round(v.duration * 10));
        \\}}, {{ once: true }});</script>
    , .{ clip, encoded });
    defer gpa.free(html);

    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(html, 400, 300);
    try h.playUntilEnd();
    try h.expect("log.filter(x => x !== 'cap:11').join()", "11101100,maybe|probably|probably,ended 20,ended");
    try h.expect("log.includes('cap:11')", "true");
    try h.expect("[v.videoWidth, v.videoHeight, v.getVideoPlaybackQuality().totalVideoFrames >= 15].join()", "96,64,true");
}

test "media elements have text tracks" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<!doctype html><video id=v muted><track id=a kind=captions label=A srclang=en></video><script>var log = [];" ++ clip ++
        \\const list = v.textTracks;
        \\log.push(list === v.textTracks, list.length, list[0] === a.track, list[0].kind, list[0].language, list[0].cues);
        \\for (const n of ["addtrack", "removetrack", "change"]) list.addEventListener(n, (e) => log.push(n + (e.track?.label ?? "")));
        \\const el = document.createElement("track"); el.kind = "metadata"; el.label = "B"; el.track.mode = "hidden"; v.appendChild(el);
        \\const late = new VTTCue(5, Infinity, "late"), early = new VTTCue(0, 0.3, "early"); early.id = "x";
        \\el.track.addCue(late); el.track.addCue(early);
        \\log.push([...el.track.cues].map(c => c.text).join("+"), el.track.cues.getCueById("x") === early, list.length);
        \\early.onenter = () => log.push("enter"); early.onexit = () => log.push("exit");
        \\const added = v.addTextTrack("chapters", "C"); added.mode = "showing"; log.push(list.length);
        \\el.track.removeCue(late); log.push(el.track.cues.length, late.track);
        \\a.remove(); log.push(list.length, list[2]);
        \\v.src = URL.createObjectURL(new Blob([clip], { type: "video/webm" })); v.onended = () => log.push("ended"); v.play();</script>
    , 400, 300);
    try h.playUntilEnd();
    try h.expect("log.slice(0, 14).join()", "true,1,true,captions,en,,early+late,true,2,3,1,,2,");
    try h.expect("log.slice(14).join()", "addtrackA,addtrackB,addtrackC,change,removetrackA,enter,exit,ended");
}

test "mutation observers hear about changes" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<div id=d></div><script>var log = [];
        \\const o = new MutationObserver((list, self) => log.push(list.map(r => r.type + " " + (r.attributeName ?? r.addedNodes.length)).join("+"), self === o));
        \\o.observe(d, { childList: true, attributes: true });
        \\d.append("a", "b"); d.id = "e"; log.push("sync");
        \\setTimeout(() => { e.title = "x"; setTimeout(() => { o.disconnect(); e.title = "y"; }); });</script>
    , 400, 300);
    try h.settle();
    try h.expect("log.join()", "sync,childList 2+attributes id,true,attributes title,true");
}

test "custom elements stay asleep in templates and run in parsed markup" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<template id=t><x-a d="[[x]]"></x-a><template><x-a d="n"></x-a></template></template><script>var log = [];
        \\customElements.define("x-a", class extends HTMLElement { static observedAttributes = ["d"]; attributeChangedCallback(n, o, v) { log.push(v); } });
        \\var made = document.createElement("template"); made.innerHTML = '<x-a d="m"></x-a>';
        \\var copy = made.content.cloneNode(true); t.cloneNode(true);
        \\var inert = t.content.ownerDocument, div = document.createElement("div");</script>
    , 400, 300);
    try h.expect("[log.length, inert === document, inert.defaultView, inert === made.content.ownerDocument, copy.ownerDocument === inert, t.content.querySelector('template').content.ownerDocument === inert].join()", "0,false,,true,true,true");
    try h.expect("t.content.firstChild.setAttribute('d', 'y'); log.push('import'); copy = document.importNode(t.content, true); log.join() + (copy.firstChild.ownerDocument === document) + (copy.lastChild.content.ownerDocument === inert) + t.innerHTML", "import,ytruetrue<x-a d=\"y\"></x-a><template><x-a d=\"n\"></x-a></template>");
    try h.expect("log = []; div.innerHTML = '<x-a d=1></x-a>'; div.insertAdjacentHTML('beforeend', '<x-a d=2></x-a>'); document.createRange().createContextualFragment('<x-a d=3></x-a>'); log.join()", "1,2,3");
}

test "elements in hidden trees are measured after styles were forgotten" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open("<div id=a><p id=b>x</div><p id=c>y", 400, 300);
    try h.expect("b.offsetWidth > 0", "true");
    page.cascade.forgetStyles();
    _ = page.style_arena.reset(.free_all);
    page.document.root.dirty.subtree = true;
    page.needs_style = true;
    page.rebuild = true;
    try h.expect("a.style.display = 'none'; var r = document.createRange(); r.selectNodeContents(b); [b.offsetWidth, b.offsetParent, b.getClientRects().length, r.getClientRects().length, b.innerText, c.offsetWidth > 0].join()", "0,,0,0,x,true");
}

test "restyling after changes gives the same styles as starting over" {
    const h = try Harness.init();
    defer h.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const page = try h.open(
        \\<style>:root { --x: 3px; --y: calc(var(--x) * 2); font-family: a, var(--none, b) } .a { --x: 5px } .b { --y: 7px; --x: 5px }
        \\* { margin-left: var(--x); padding-left: var(--y) } .a .b { width: 1px } .a > .c { width: 2px } .b + .c { width: 3px } .c ~ div { height: 4px }
        \\:hover { top: 1px } .a:hover .b { top: 2px } .b:hover + * { top: 3px } div:not(.a:hover) { left: 1px } :is(.a:hover .c) { left: 2px } p:active > * { left: 3px }
        \\:focus { right: 1px } .c:focus ~ .a { right: 2px } .a:focus-within .c { right: 3px } div:has(:focus) .b { bottom: 1px }
        \\input:checked + * { height: 5px } input:checked { height: 6px } fieldset :disabled { width: 7px } :disabled + .a { width: 8px }
        \\p:nth-child(2n) { max-width: 1px } div:first-child .a { max-width: 2px } :empty { max-width: 3px } #i .a { min-width: 1px } #i + .b { min-width: 2px }
        \\[title] .c { min-width: 3px } [title=x] { min-width: 4px } .c::before { content: "x"; width: var(--x) } .a .c::after { content: "y" }
        \\.b { font: 10px var(--none, c); box-shadow: 0 0 1px red; transform: translate(1px) } .d { display: none } .a { font-size: 2em } .c { grid-template-columns: 1fr 2px }</style>
        \\<body><div class=a><div class=b><p class=c>1<p>2<p class="a b"></div><fieldset><input type=checkbox><div class=c><input></div></fieldset></div>
        \\<div id=i tabindex=0><p class=b><input type=checkbox><span class=a></span></p><div class=c tabindex=0><p>3</div></div>
    , 400, 300);
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..1500) |round| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const change = switch (r.uintLessThan(u8, 9)) {
            0, 1, 2 => try std.fmt.allocPrint(arena, "x.classList.toggle('{c}')", .{"abcd"[r.uintLessThan(usize, 4)]}),
            3 => "x.focus()",
            4 => "document.activeElement?.blur(); if (x.type == 'checkbox') x.checked = !x.checked",
            5 => "x.toggleAttribute('disabled')",
            6 => "x.id = x.id ? '' : 'i'; x.title = x.title ? '' : 'x'",
            7 => "try { y.append(x) } catch {}",
            else => "try { y.before(x) } catch {}",
        };
        const code = try std.fmt.allocPrint(arena, "(all=>{{const x=all[{d}%all.length],y=all[{d}%all.length];{s}}})(document.body.querySelectorAll('*'))", .{ r.int(u8), r.int(u8), change });
        if (std.mem.startsWith(u8, change, "try")) {
            _ = try h.eval("document.activeElement?.blur()");
            try h.input.leave();
        }
        _ = h.eval(code) catch |err| if (err != error.JsException) return err;
        if (r.uintLessThan(u8, 3) == 0) try h.input.move(r.float(f32) * 100, r.float(f32) * 300);
        try page.ensureLayout();

        const Styles = std.AutoHashMapUnmanaged(*const @import("../dom.zig").Node, @import("../css/style.zig").Computed);
        var kept: Styles = .empty;
        const root = page.document.root;
        const c = &page.cascade;
        var it: ?*@import("../dom.zig").Node = root.following(root);
        while (it) |n| : (it = n.following(root)) if (n.data == .element) try kept.put(arena, n, (try c.styleOf(n)).*);
        c.forgetStyles();
        root.dirty.subtree = true;
        page.needs_style = true;
        try page.ensureStyle();
        var entries = kept.iterator();
        while (entries.next()) |entry| {
            const fresh = (try c.styleOf(@constCast(entry.key_ptr.*))).*;
            inline for (@typeInfo(@TypeOf(fresh)).@"struct".field_names) |which| {
                const a: ?*const @import("../css/style.zig").Style = @field(entry.value_ptr, which);
                const other: ?*const @import("../css/style.zig").Style = @field(fresh, which);
                try std.testing.expectEqual(other == null, a == null);
                if (a) |s| {
                    var x = s.*;
                    var y = other.?.*;
                    try std.testing.expectEqual(x.fonts, y.fonts);
                    x.fonts = null;
                    y.fonts = null;
                    x.custom = null;
                    y.custom = null;
                    std.testing.expectEqualDeep(y, x) catch |err| {
                        std.debug.print("round {d}, {s}, <{s} class='{s}'> {s}\n", .{ round, change, entry.key_ptr.*.element().?.name, entry.key_ptr.*.attr("class") orelse "", which });
                        return err;
                    };
                }
            }
        }
    }
}

test "elements that come and go restyle what depends on their position" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<style>.a + .b { left: 1px } :is(.b ~ .c) p { left: 2px } .d:empty ~ p { left: 3px } .e:last-child { left: 4px } .e:first-child ~ s { left: 5px }</style>
        \\<div class=b id=b></div><div class=c id=c><p id=p></p></div><div><i class=d id=d></i><p id=q></p></div><div id=l><u class=e id=e></u><s id=s></s></div>
        \\<script>const [b, p, q, e, s] = [..."bpqes"].map(i => document.getElementById(i)), left = () => [b, p, q, e, s].map(n => getComputedStyle(n).left).join(), make = name => Object.assign(document.createElement("a"), { className: name });</script>
    , 400, 300);
    try h.expect("left()", "auto,2px,3px,auto,5px");
    try h.expect("b.before(make('a')); d.append('x'); s.remove(); left()", "1px,2px,auto,4px,");
    try h.expect("b.previousSibling.remove(); d.textContent = ''; e.before(make('')); e.after(s); left()", "auto,2px,3px,auto,auto");
    try h.expect("b.remove(); l.firstChild.remove(); left()", ",auto,3px,auto,5px");
}

test "style sheets in shadow trees restyle their tree and host" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<style>p { left: 1px }</style><p id=o></p><div id=d><p id=c></p></div>
        \\<script>const root = d.attachShadow({ mode: "open" }); root.innerHTML = "<p></p><slot></slot>";
        \\const left = () => [o, d, c, root.firstChild].map(n => getComputedStyle(n).left).join(), sheet = new CSSStyleSheet();</script>
    , 400, 300);
    try h.expect("left()", "1px,auto,1px,auto");
    try h.expect("sheet.replaceSync('p { left: 2px } :host { left: 3px } ::slotted(p) { left: 4px }'); root.adoptedStyleSheets = [sheet]; left()", "1px,3px,1px,2px");
    try h.expect("sheet.replaceSync('p { left: 7px }'); left()", "1px,auto,1px,7px");
    try h.expect("sheet.replaceSync('p { left: 2px } :host { left: 3px } ::slotted(p) { left: 4px }'); left()", "1px,3px,1px,2px");
    try h.expect("const style = document.createElement('style'); style.textContent = 'p, :host { left: 5px }'; root.append(style); left()", "1px,3px,1px,2px");
    try h.expect("root.adoptedStyleSheets = []; left()", "1px,5px,1px,5px");
    try h.expect("style.textContent = 'p { left: 6px }'; left()", "1px,auto,1px,6px");
    try h.expect("style.remove(); left()", "1px,auto,1px,auto");
}

test "random documents survive scripts, layout and painting" {
    const h = try Harness.init();
    defer h.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pixels: [100 * 80]u32 = undefined;

    const tags = [_][]const u8{ "div", "p", "span", "b", "ul", "li", "table", "td", "pre", "a", "input", "img alt=x", "br", "hr", "select", "h1", "textarea", "button", "/div", "/p", "/span", "/b", "/ul", "/li", "/table", "/pre" };
    const texts = [_][]const u8{ "word ", "a-b", "\u{4e2d}\u{6587}", "\xff\xc3", "\n", "  ", "&nbsp;", "\u{200b}", "\t", "\u{5d0}\u{5d1} 1", "(\u{628}\u{644}\u{627}", "\u{202e}x", "\u{915}\u{94d}\u{937}\u{93f}" };
    const properties = [_][]const u8{ "margin", "padding", "border", "width", "height", "min-width", "max-width", "min-height", "display", "font-size", "line-height", "font", "text-indent", "text-align", "white-space", "letter-spacing", "vertical-align", "background", "box-sizing", "list-style", "color", "float", "clear", "flex", "gap", "flex-wrap", "grid-template-columns", "position", "border-radius", "overflow", "max-height", "top", "right", "flex-direction", "align-items", "box-shadow", "transform", "opacity", "direction", "unicode-bidi", "margin-inline", "font-variant" };
    const values = [_][]const u8{
        "0",            "-1e30px",          "1e30px",       "-50%",           "1000%",       "3px",           "auto",      "calc(100% - 5px)", "calc(1px / 0)", "inherit",  "initial", "1px solid red",
        "9e9px dotted", "3px dashed #1234", "inline-block", "block",          "inline",      "list-item",     "pre",       "nowrap",           "pre-wrap",      "0.0001px", "super",   "1e9",
        "right",        "center",           "border-box",   "10px/2 mono",    "lower-roman", "var(--x, 4px)", "-2em",      "thick double",     "flex",          "grid",     "left",    "table",
        "both",         "wrap",             "1fr 2fr",      "repeat(3, 1fr)", "hidden",      "50%",           "relative",  "inline-flex",      "absolute",      "column",   "fixed",   "0 1px 5px red",
        "rotate(9deg)", "0.5",              "rtl",          "ltr",            "isolate",     "bidi-override", "plaintext", "small-caps",
    };
    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    for (0..150) |_| {
        _ = arena_state.reset(.retain_capacity);
        var html: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 40)) |_| {
            const tag = tags[r.uintLessThan(usize, tags.len)];
            try html.print(arena, "<{s}", .{tag});
            if (tag[0] != '/') {
                try html.appendSlice(arena, " style='");
                for (0..r.uintLessThan(usize, 4)) |_| try html.print(arena, "{s}:{s};", .{ properties[r.uintLessThan(usize, properties.len)], values[r.uintLessThan(usize, values.len)] });
                try html.append(arena, '\'');
            }
            try html.print(arena, ">{s}", .{texts[r.uintLessThan(usize, texts.len)]});
        }
        errdefer std.debug.print("input: {s}\n", .{html.items});
        const width: f32 = @floatFromInt(r.uintLessThan(u32, 300) + 1);
        const page = try h.open(html.items, width, 80);
        for (0..4) |_| {
            var code: std.ArrayList(u8) = .empty;
            try code.print(arena, "(all=>{{const x=all[{d}%all.length],y=all[{d}%all.length];x.style.setProperty('{s}','{s}');try{{y.append(x)}}catch{{}}document.body.offsetHeight}})(document.body.querySelectorAll('*'))", .{ r.int(u8), r.int(u8), properties[r.uintLessThan(usize, properties.len)], values[r.uintLessThan(usize, values.len)] });
            _ = h.eval(code.items) catch |err| if (err != error.JsException) return err;
            try page.ensureLayout();
            try std.testing.expect(!std.math.isNan(page.tree.height));
            _ = try geometry.hitTest(page, r.float(f32) * width, r.float(f32) * 80);
            var canvas: Canvas = .init(&pixels, 100, 80);
            var painter: Painter = .{ .canvas = &canvas, .lib = h.lib, .scale = 0.5 + r.float(f32) * 2, .y = -r.float(f32) * 100 };
            try painter.document(page.tree);
        }
    }
}

test "fetch ignores redefined properties of a request" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<script>var log = [], q = new Request("data:application/json;base64,eyJhIjoxfQ==");
        \\Object.defineProperty(q, "url", { get: () => "http://127.0.0.1:1/" });
        \\Object.defineProperty(q, "method", { get: () => "POST" });
        \\fetch(q).then(async r => log.push(r.status, r.headers.get("content-type"), (await r.json()).a), e => log.push(e.message));
        \\const p = new Request(new Request("http://a.test/x", { method: "post", body: "b", headers: { a: "c" } }));
        \\p.text().then(t => log.push(p.method, t, p.headers.get("a")));</script>
    , 400, 300);
    try h.settle();
    try h.expect("log.sort().join()", "1,200,POST,application/json,b,c");
}

test "history methods act on the history they are called on" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<iframe id=f></iframe><script>
        \\const replace = f.contentWindow.history.replaceState.bind(history), before = history.length;
        \\replace({ a: 1 }, "", "#b");
        \\var log = [location.hash, history.state.a, f.contentWindow.history.state, history.length - before];
        \\try { History.prototype.back.call({}); } catch (e) { log.push(e.name); }</script>
    , 400, 300);
    try h.settle();
    try h.expect("log.join()", "#b,1,,0,TypeError");
}

fn answerSignIn(request: *std.http.Server.Request, _: *u32) !void {
    var target_buffer: [100]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buffer, "{s}", .{request.head.target});
    var seen_buffer: [1000]u8 = undefined;
    var seen: std.Io.Writer = .fixed(&seen_buffer);
    try seen.print("{t}", .{request.head.method});
    var headers = request.iterateHeaders();
    while (headers.next()) |h| {
        for ([_][]const u8{ "cookie", "content-type" }) |name| if (std.ascii.eqlIgnoreCase(h.name, name)) try seen.print("|{s}", .{h.value});
        if (std.ascii.eqlIgnoreCase(h.name, "origin")) try seen.writeAll("|from page");
    }
    var sec_buffer: [500]u8 = undefined;
    var sec: std.Io.Writer = .fixed(&sec_buffer);
    for ([_][]const u8{ "site", "mode", "dest", "user" }) |part| {
        headers = request.iterateHeaders();
        while (headers.next()) |h| if (std.ascii.startsWithIgnoreCase(h.name, "sec-fetch-") and std.ascii.eqlIgnoreCase(h.name["sec-fetch-".len..], part)) try sec.print("{s} ", .{h.value});
    }
    if (request.head.method == .POST) {
        var buffer: [100]u8 = undefined;
        const body = try request.readerExpectNone(&buffer).allocRemaining(gpa, .limited(1000));
        defer gpa.free(body);
        try seen.print("|{s}", .{body});
    }
    if (std.mem.startsWith(u8, target, "/sec")) {
        const is_script = std.mem.endsWith(u8, target, ".js");
        const text = try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ if (is_script) "log.push('" else "", std.mem.trim(u8, sec.buffered(), " "), if (is_script) "')" else "" });
        defer gpa.free(text);
        return request.respond(text, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = if (is_script) "text/javascript" else "text/html" }} });
    }
    if (std.mem.eql(u8, target, "/")) return request.respond(
        \\<form method=post action=/check><input name=user value="a b&c"><textarea name=t>é</textarea><button id=go name=how value=1>Go</button></form>
        \\<script>document.cookie = "script=1"; document.cookie = "hidden=0; HttpOnly"</script>
    , .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/html" }} });
    if (std.mem.eql(u8, target, "/check")) {
        const session = try std.fmt.allocPrint(gpa, "got={x}", .{seen.buffered()});
        defer gpa.free(session);
        return request.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &.{
            .{ .name = "location", .value = "/step" },
            .{ .name = "set-cookie", .value = "session=2; HttpOnly" },
            .{ .name = "set-cookie", .value = session },
        } });
    }
    if (std.mem.eql(u8, target, "/step")) return request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{
        .{ .name = "location", .value = "home" },
        .{ .name = "set-cookie", .value = "got=; Max-Age=0" },
        .{ .name = "set-cookie", .value = "form=" },
    } });
    try request.respond(seen.buffered(), .{ .keep_alive = false, .extra_headers = &.{
        .{ .name = "content-type", .value = "text/plain" },
        .{ .name = "set-cookie", .value = "late=3; HttpOnly" },
    } });
}

test "forms that are posted sign in with cookies set by redirects" {
    const h = try Harness.init();
    defer h.deinit();
    var site: Site = undefined;
    try site.listen(answerSignIn);
    defer site.stop();
    const url = try site.url("/");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.expect("document.cookie", "script=1");

    _ = try h.eval("go.click()");
    const wanted = h.engine.navigation.?.push;
    try std.testing.expectEqualStrings("user=a+b%26c&t=%C3%A9&how=1", wanted.post.?.body);
    try std.testing.expectEqualStrings("application/x-www-form-urlencoded", wanted.post.?.content_type);
    h.engine.navigation = null;
    try h.load(wanted);
    try h.expect("location.pathname + ' ' + document.body.textContent.trim()", "/home GET|script=1; session=2; form=");
    try h.expect("document.cookie", "script=1; form=");

    _ = try h.eval(
        \\var log = [];
        \\(async () => { for (const credentials of ["omit", "same-origin"]) {
        \\  const r = await fetch("/echo", { method: "POST", body: "x", headers: { "content-type": "a/b", cookie: "fake=1" }, credentials });
        \\  log.push(await r.text(), r.headers.get("set-cookie")); } log.push("done"); })()
    );
    try h.waitForLog();
    try h.expect("log.join()", "POST|a/b|from page|x,,POST|a/b|from page|script=1; session=2; form=; late=3|x,,done");
}

test "a property that was missing is found once it is added" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    try h.expect("var a=[1],s=Symbol.isConcatSpreadable,r=[];r.push([].concat(a,a).length);Array.prototype[s]=false;r.push([].concat(a,a).length);delete Array.prototype[s];r.push([].concat(a,a).length);Object.prototype[s]=false;r.push([].concat(a,a).length);delete Object.prototype[s];a[s]=false;r.push([].concat(a,a).length);r+''", "2,3,2,3,2");
    try h.expect("class P{};class Q extends P{};var q=new Q,k='late',t=[];for(const f of [()=>{},()=>{P.prototype[k]=1},()=>{Object.setPrototypeOf(Q.prototype,{late:2})},()=>{q[k]=3}]){f();t.push(Reflect.get(q,k),q[k])}t.join()", ",,1,1,2,2,3,3");
}

test "joining numbers" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    try h.expect("[0,-0,9,10,-10,2147483647,-2147483648,4294967296,1.5,null,'é',[7,[8]]].join('-')", "0-0-9-10--10-2147483647--2147483648-4294967296-1.5--é-7,8");
}

test "requests say what they are for" {
    const h = try Harness.init();
    defer h.deinit();
    var site: Site = undefined;
    try site.listen(answerSignIn);
    defer site.stop();
    const url = try site.url("/sec");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.expect("document.body.textContent", "none navigate document ?1");
    _ = try h.eval(
        \\var log = [], add = (tag, set) => new Promise((done) => { const e = document.createElement(tag); e.onload = () => done(e); Object.assign(e, set); document.body.append(e); });
        \\(async () => {
        \\  log.push(await (await fetch("/sec")).text(), await (await fetch("/sec", { mode: "no-cors" })).text());
        \\  await add("script", { src: "/sec1.js" }); await add("script", { src: "/sec2.js", type: "module" });
        \\  log.push((await add("iframe", { src: "/sec" })).contentDocument.body.textContent, "done"); })()
    );
    try h.waitForLog();
    try h.expect("log.join()", "same-origin cors empty,same-origin no-cors empty,same-origin no-cors script,same-origin cors script,same-origin navigate iframe,done");
    for ([_][]const u8{ "same-origin navigate document", "same-origin navigate document ?1" }, 0..) |wanted, i| {
        if (i == 1) h.engine.activated_at = h.engine.now();
        _ = try h.eval("location.href = '/sec?again" ++ "' + Math.random()");
        const to = h.engine.navigation.?.push;
        h.engine.navigation = null;
        try h.load(to);
        try h.expect("document.body.textContent", wanted);
    }
}

test "Web Crypto and interfaces that pages cannot construct" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    try evalFile(h, "testdata/crypto.js");
    try h.engine.checkpoint();
    try h.expect("log.join()", "a9993e364706816a,ba7816bf8f01cfea,cb00753f45a35e8b,ddaf35a193617aba,5bdcc146bf60754e,false,0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf,00000000000000000000000000000000,altered OperationError,64,true,false,export InvalidAccessError,wrong use InvalidAccessError,key TypeError,true,64,true,navigator TypeError,getter TypeError,screen TypeError,permission TypeError,[object Screen],0,geolocation,done");
}

test "WebGL draws like other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    try evalFile(h, "testdata/webgl.js");
    try h.expect("log.map(String).join(String.fromCharCode(10))", @embedFile("webgl.txt"));
}

fn answerFile(request: *std.http.Server.Request, count: *u32) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const target = try a.dupe(u8, request.head.target);
    const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
    if (std.mem.eql(u8, path, "/app/go")) {
        var it = request.iterateHeaders();
        const port = while (it.next()) |x| {
            if (std.ascii.eqlIgnoreCase(x.name, "host")) break x.value[std.mem.findScalar(u8, x.value, ':').? + 1 ..];
        } else "80";
        const to = try std.fmt.allocPrint(a, "http://localhost:{s}/foreign.html", .{port});
        return request.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = to }} });
    }
    if (std.mem.cutPrefix(u8, path, "/count/")) |rest| {
        count.* += 1;
        const text = try std.fmt.allocPrint(a, "{s}globalThis.seen = {d}; {s}", .{ if (std.mem.endsWith(u8, rest, ".html")) "<script>" else "", count.*, if (std.mem.endsWith(u8, rest, ".html")) "</script>" else "" });
        const rule: std.http.Header = if (std.mem.startsWith(u8, rest, "fresh")) .{ .name = "cache-control", .value = "max-age=1000" } else if (std.mem.startsWith(u8, rest, "clear")) .{ .name = "clear-site-data", .value = "\"*\"" } else .{ .name = "cache-control", .value = "max-age=0" };
        const cookie: std.http.Header = .{ .name = "set-cookie", .value = "seen=1; Max-Age=1000; Path=/" };
        const type_: std.http.Header = .{ .name = "content-type", .value = if (std.mem.endsWith(u8, rest, "js")) "text/javascript" else "text/html" };
        return request.respond(text, .{ .keep_alive = false, .extra_headers = if (std.mem.startsWith(u8, rest, "clear")) &.{ type_, rule } else &.{ type_, rule, cookie } });
    }
    if (std.mem.eql(u8, path, "/moved.js")) return request.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = "/foreign.js?landed=1" }} });
    const kind: []const u8 = if (std.mem.endsWith(u8, path, "js")) "text/javascript" else if (std.mem.endsWith(u8, path, ".css")) "text/css" else "text/html";
    const headers = [_]std.http.Header{.{ .name = "content-type", .value = kind }};
    for ([_][]const u8{ "/live/", "/module/", "/refuses/", "/hostile/", "/storage/", "/storage/module/" }) |x| if (std.mem.eql(u8, x, path)) return request.respond("<p>frame", .{ .keep_alive = false, .extra_headers = &headers });
    const name = try std.mem.concat(a, u8, &.{ if (std.mem.startsWith(u8, path, "/fonts/") or std.mem.startsWith(u8, path, "/storage/")) "testdata" else "testdata/workers", path, if (std.mem.endsWith(u8, path, "/")) "index.html" else "" });
    var body = std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(1 << 20)) catch return request.respond("missing", .{ .status = .not_found, .keep_alive = false });
    if (std.mem.eql(u8, path, "/changing.js")) {
        count.* += 1;
        body = try std.fmt.allocPrint(a, "const count = {d};\n{s}", .{ count.*, body });
    }
    try request.respond(body, .{ .keep_alive = false, .extra_headers = &headers });
}

pub const Site = struct {
    server: std.Io.net.Server,
    serving: std.Io.Future(void),

    pub fn start(s: *Site) !void {
        return s.listen(answerFile);
    }

    /// Has each request answered by `answer`, which can count in the number that it is given.
    fn listen(s: *Site, comptime answer: anytype) !void {
        const serve = struct {
            fn serve(server: *std.Io.net.Server) void {
                var count: u32 = 0;
                while (true) {
                    const stream = server.accept(io) catch return;
                    defer stream.close(io);
                    var in: [4096]u8 = undefined;
                    var out: [4096]u8 = undefined;
                    var reader = stream.reader(io, &in);
                    var writer = stream.writer(io, &out);
                    var http: std.http.Server = .init(&reader.interface, &writer.interface);
                    var request = http.receiveHead() catch continue;
                    answer(&request, &count) catch continue;
                }
            }
        }.serve;
        s.server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        s.serving = try io.concurrent(serve, .{&s.server});
    }

    pub fn stop(s: *Site) void {
        s.serving.cancel(io);
        s.server.deinit(io);
    }

    pub fn url(s: *const Site, path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}{s}", .{ s.server.socket.address.getPort(), path });
    }
};

fn evalFile(h: *Harness, path: []const u8) !void {
    const code = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(code);
    _ = try h.eval(code);
}

fn runFile(h: *Harness, path: []const u8) !void {
    try evalFile(h, path);
    try h.waitForLog();
}

test "site data is there after a restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const profile = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var site: Site = undefined;
    try site.start();
    var is_serving = true;
    defer if (is_serving) site.stop();
    const url = try site.url("/storage/");
    defer gpa.free(url);
    const missing = try site.url("/storage/gone.html");
    defer gpa.free(missing);
    {
        const h = try Harness.init();
        defer h.deinit();
        try h.engine.data.store.start(profile);
        try h.load(.{ .url = url });
        try runFile(h, "testdata/storage/write.js");
        try h.expect("log.join()", "done");
    }
    {
        const h = try Harness.init();
        defer h.deinit();
        try h.engine.data.store.start(profile);
        try h.load(.{ .url = url });
        try runFile(h, "testdata/storage/read.js");
        try h.expectFile("log.join(String.fromCharCode(10))", "testdata/storage/expected.txt");
    }
    site.stop();
    is_serving = false;
    const h = try Harness.init();
    defer h.deinit();
    try h.engine.data.store.start(profile);
    try h.load(.{ .url = missing });
    try h.expect("document.title + location.pathname", "offline/storage/gone.html");
}

fn readBody(h: *Harness, code: []const u8) ![]const u8 {
    const script = try std.fmt.allocPrint(gpa, "log = []; ({s}).then((r) => r.text()).then((t) => log.push(/seen = (\\d+)/.exec(t)[1]), (e) => log.push(e.name)).then(() => log.push('done'))", .{code});
    defer gpa.free(script);
    _ = try h.eval(script);
    try h.waitForLog();
    return h.eval("log[0]");
}

test "the HTTP cache lasts, keeps sites apart and follows reloads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const profile = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var site: Site = undefined;
    try site.start();
    defer site.stop();
    const url = try site.url("/count/page.html");
    defer gpa.free(url);
    const other = try std.fmt.allocPrint(gpa, "http://localhost:{d}/count/page.html", .{site.server.socket.address.getPort()});
    defer gpa.free(other);
    const fresh = try std.fmt.allocPrint(gpa, "fetch('{s}/fresh', {{ mode: 'same-origin' }})", .{url[0 .. url.len - "/page.html".len]});
    defer gpa.free(fresh);
    const elsewhere = try std.fmt.allocPrint(gpa, "fetch('{s}/fresh', {{ mode: 'no-cors', credentials: 'include' }}).then(() => fetch('/count/number'))", .{url[0 .. url.len - "/page.html".len]});
    defer gpa.free(elsewhere);
    for (0..2) |round| {
        const h = try Harness.init();
        defer h.deinit();
        h.client.cache = try net.Cache.open(gpa, io, profile);
        defer h.client.cache.?.close();
        defer h.engine.clearCache();
        try h.load(.{ .url = url });
        if (round == 1) {
            try h.expect("seen", "7");
            try std.testing.expectEqualStrings("2", try readBody(h, fresh));
            try h.load(.{ .url = url, .cache = .force_cache });
            try h.expect("seen", "7");
            try h.load(.{ .url = url, .cache = .no_cache });
            try h.expect("seen", "8");
            continue;
        }
        try h.expect("seen", "1");
        try std.testing.expectEqualStrings("2", try readBody(h, fresh));
        try std.testing.expectEqualStrings("2", try readBody(h, fresh));
        try std.testing.expectEqualStrings("3", try readBody(h, "fetch('/count/stale')"));
        try std.testing.expectEqualStrings("3", try readBody(h, "fetch('/count/stale', { cache: 'force-cache' })"));
        try std.testing.expectEqualStrings("TypeError", try readBody(h, "fetch('/count/never', { cache: 'only-if-cached', mode: 'same-origin' })"));
        try h.load(.{ .url = other });
        try h.expect("seen", "4");
        try std.testing.expectEqualStrings("6", try readBody(h, elsewhere));
    }
}

test "Clear-Site-Data removes what it names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const profile = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var site: Site = undefined;
    try site.start();
    defer site.stop();
    const url = try site.url("/storage/");
    defer gpa.free(url);
    {
        const h = try Harness.init();
        defer h.deinit();
        h.client.cache = try net.Cache.open(gpa, io, profile);
        defer h.client.cache.?.close();
        try h.engine.data.store.start(profile);
        try h.load(.{ .url = url });
        try runFile(h, "testdata/storage/write.js");
        try std.testing.expectEqualStrings("1", try readBody(h, "fetch('/count/fresh')"));
        try h.expect("localStorage.length + document.cookie", "2seen=1");
        try std.testing.expectEqualStrings("2", try readBody(h, "fetch('/count/clear')"));
        try h.expect("localStorage.length + sessionStorage.length + document.cookie", "0");
        try std.testing.expectEqualStrings("3", try readBody(h, "fetch('/count/fresh')"));
        _ = try h.eval("setTimeout(() => {}); log = []; (async () => { log.push((await caches.keys()).length, (await indexedDB.databases()).length, (await navigator.serviceWorker.getRegistrations()).length); localStorage.after = 1; await caches.open('after'); })().catch((e) => log.push(e.stack)).then(() => log.push('done'))");
        try h.waitForLog();
        try h.expect("log.join()", "0,0,0,done");
    }
    const h = try Harness.init();
    defer h.deinit();
    try h.engine.data.store.start(profile);
    try h.load(.{ .url = url });
    _ = try h.eval("setTimeout(() => {}); var log = []; (async () => { log.push(Object.keys(localStorage), await caches.keys(), (await indexedDB.databases()).length, (await navigator.serviceWorker.getRegistrations()).length, 'done'); })()");
    try h.waitForLog();
    try h.expect("log.join()", "after,after,0,0,done");
}

test "stored values survive, in order, and damage to them is harmless" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    const vm = h.engine.vm;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    vm.enterNative();
    h.engine.enter(h.engine.top.?);
    const v = try vm.evaluate("var o = { a: [1, , 2.5, 'x', '\\u4f60'], d: new Date(5), r: /x/g, m: new Map([[1, new Set([2])]]), b: new Uint16Array([1, 2]).subarray(1), v: new DataView(new ArrayBuffer(9), 1, 4), n: -5n, e: new TypeError('m'), o: Object('s'), f: new Blob(['blob'], { type: 'a/b' }) }; o.self = o; o", "test");
    const good = try serialize.encode(vm, a, v);
    const back = (try serialize.decode(vm, good)).?;
    try std.testing.expectEqualStrings(try h.engine.describe(v, 0), try h.engine.describe(back, 0));
    try std.testing.expectEqualSlices(u8, good, try serialize.encode(vm, a, back));

    const ordered = [_][]const u8{ "-Infinity", "-2", "-0.5", "0", "1e-300", "1", "Infinity", "new Date(-1)", "new Date(1)", "''", "'\\0'", "'a'", "'a\\0'", "'ab'", "'\\x7e'", "'\\x7f'", "'\\u407e'", "'\\u407f'", "'\\ud800'", "'\\uffff'", "new ArrayBuffer(0)", "new Uint8Array([0]).buffer", "new Uint8Array([255]).buffer", "[]", "[1]", "[1, 1]", "['']", "[[]]" };
    var last: []const u8 = "";
    for (ordered) |code| {
        var out: std.ArrayList(u8) = .empty;
        try serialize.encodeKey(vm, a, &out, try vm.evaluate(code, "test"));
        try std.testing.expect(std.mem.lessThan(u8, last, out.items));
        last = out.items;
        var again: std.ArrayList(u8) = .empty;
        try serialize.encodeKey(vm, a, &again, (try serialize.decodeKey(vm, out.items)).?);
        try std.testing.expectEqualSlices(u8, out.items, again.items);
    }

    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for (0..20000) |i| {
        const from = if (i % 2 == 0) good else last;
        const bad = try gpa.dupe(u8, from);
        defer gpa.free(bad);
        for (0..r.intRangeAtMost(usize, 1, 5)) |_| bad[r.uintLessThan(usize, bad.len)] = if (r.boolean()) r.int(u8) else r.uintLessThan(u8, 24);
        const cut = bad[0..if (r.boolean()) bad.len else r.uintLessThan(usize, bad.len)];
        _ = (if (i % 2 == 0) serialize.decode(vm, cut) else serialize.decodeKey(vm, cut)) catch |err| if (err != error.JsException) return err;
    }
}

test "service workers behave like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    var site: Site = undefined;
    try site.start();
    var is_serving = true;
    defer if (is_serving) site.stop();
    const url = try site.url("/app/index.html");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.waitForLog();
    try h.expectFile("log.map(String).join(String.fromCharCode(10))", "testdata/workers/app/expected.txt");

    _ = try h.eval(
        \\var tried = []; (async () => {
        \\  const sw = navigator.serviceWorker, reg = await sw.register("../hostile.js", { scope: "../hostile/" }), wait = () => new Promise((r) => setTimeout(r, 5));
        \\  while (reg.active?.state !== "activated") await wait();
        \\  const frame = async (u) => { const f = document.createElement("iframe"); f.src = u; await new Promise((r) => { f.onload = r; document.body.append(f); }); return f; };
        \\  const f = await frame("../live/"); f.remove(); const inner = await frame("../hostile/");
        \\  tried.push(await (await inner.contentWindow.fetch("steal?url=" + encodeURIComponent("http://localhost:" + location.port + "/moved.js"))).text());
        \\  addEventListener("message", (e) => tried.push(e.data));
        \\  tried.push(await inner.contentWindow.fetch("file").then((r) => "read " + r.status, (e) => e.name));
        \\  for (const u of ["file", "forged", "headers"]) { const x = await frame("../hostile/" + u); await wait(); try { tried.push(u + " " + x.contentDocument?.title); } catch (e) { tried.push(e.name); } }
        \\})().catch((e) => tried.push(e.stack)).then(() => tried.push("done"))
    );
    try h.waitFor("String(tried.at(-1))");
    try h.expect("tried.join()", "nothing seen,TypeError,file Cannot load page,forged Cannot load page,headers TypeError,headers ,done");

    site.stop();
    is_serving = false;
    const offline = try std.mem.replaceOwned(u8, gpa, url, "index.html", "offline");
    defer gpa.free(offline);
    try h.load(.{ .url = offline });
    try h.expect("[document.title, location.pathname, p.textContent, !!navigator.serviceWorker.controller].join()", "app,/app/offline,hello,true");
    try h.load(.{ .url = "data:text/html,<p>x" });
    try h.expect("['serviceWorker' in navigator, typeof caches].join()", "false,undefined");
}

test "workers behave like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    var site: Site = undefined;
    try site.start();
    defer site.stop();
    const url = try site.url("/own/index.html");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.waitForLog();
    try h.expectFile("log.map(String).join(String.fromCharCode(10))", "testdata/workers/own/expected.txt");

    try std.testing.expect(h.engine.threads.children.items.len > 0);
    try h.load(.{ .url = "data:text/html,<p>x" });
    for (0..2000) |_| {
        h.engine.vm.collect();
        try h.settle();
        if (h.engine.threads.children.items.len == 0) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(0, h.engine.threads.children.items.len);
}

test "web fonts load and behave like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    var site: Site = undefined;
    try site.start();
    defer site.stop();
    const url = try site.url("/fonts/");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.waitForLog();
    try h.expectFile("log.map(String).join(String.fromCharCode(10))", "testdata/fonts/expected.txt");

    _ = try h.eval("log = []; new FontFace('Far', `url(http://localhost:${location.port}/fonts/inter.woff2)`).load().then(() => 'read', (e) => e.name).then((x) => log.push(x, 'done'))");
    try h.waitForLog();
    try h.expect("log.join()", "NetworkError,done");
}

test "WebGL draws the same on many threads as on one" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    _ = try h.eval(
        \\const canvas = document.createElement("canvas"); canvas.width = canvas.height = 256;
        \\const gl = canvas.getContext("webgl2", { antialias: false });
        \\const p = gl.createProgram();
        \\const vs = `#version 300 es
        \\in vec4 p; out vec3 v; flat out int n; void main() { v = p.xyz * p.w; n = gl_VertexID; gl_Position = p; }`;
        \\const fs = `#version 300 es
        \\precision highp float; in vec3 v; flat in int n; out vec4 o;
        \\void main() { if (sin(v.x * 40.) > .9) discard; o = vec4(fract(v * 3.) + fwidth(v), float(n % 7) / 7.); }`;
        \\for (const [t, s] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) { const x = gl.createShader(t); gl.shaderSource(x, s); gl.compileShader(x); gl.attachShader(p, x); }
        \\gl.linkProgram(p); gl.useProgram(p);
        \\let seed = 7; const random = () => (seed = seed * 16807 % 2147483647) / 2147483647;
        \\const data = Float32Array.from({ length: 3600 }, (_, i) => i % 4 === 3 ? 1 + random() : random() * 3 - 1.5);
        \\gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, data, gl.STATIC_DRAW);
        \\gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 4, gl.FLOAT, false, 0, 0);
        \\gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA); gl.enable(gl.DEPTH_TEST);
        \\const pixels = () => { const out = new Uint8Array(262144); gl.readPixels(0, 0, 256, 256, gl.RGBA, gl.UNSIGNED_BYTE, out); return out; };
        \\gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT); gl.drawArrays(gl.TRIANGLES, 0, 900); const all = pixels();
        \\gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT); gl.enable(gl.SCISSOR_TEST);
        \\for (let i = 0; i < 256; i++) { gl.scissor(i % 16 * 16, (i >> 4) * 16, 16, 16); for (let k = 0; k < 900; k += 30) gl.drawArrays(gl.TRIANGLES, k, 30); }
        \\const parts = pixels();
    );
    try h.expect("all.every((x, i) => x === parts[i]) + ' ' + (new Set(all).size > 200) + ' ' + gl.getError()", "true true 0");
}

test "WebGL 2 draws like other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("<p>x", 100, 100);
    try evalFile(h, "testdata/webgl2.js");
    try h.expect("log.map(String).join(String.fromCharCode(10))", @embedFile("webgl2.txt"));
}

test "IndexedDB" {
    const h = try Harness.init();
    defer h.deinit();
    try h.load(.{ .url = "file:///dev/null" });
    try evalFile(h, "testdata/indexeddb.js");
    try h.engine.checkpoint();
    try h.waitForLog();
    try h.expect("log.join()", "upgrade 0 2,2,people+plain,1,2,10,11,duplicate ConstraintError,unique ConstraintError,no key DataError,function DataCloneError,-1|7|date or bytes|a|b|date or bytes|date or bytes|1,a,complete,5,4,2,1+2,,readonly ReadOnlyError,Al:2 Bo:1 Bo:10 Cy:11,Al:2 Bo:1 Cy:11,Cy:11 Bo:10 Bo:1 Al:2,Cy:11 Bo:1 Al:2,1:1 10:10,2:2 10:10,finished TransactionInactiveError,abort,4,abort,ConstraintError,1Bo!+10Bo!+11Cy!,wrote+read 2,old version VersionError,asked 2 3,aborted upgrade AbortError,2,true,1,1,done");
}

fn answerCors(request: *std.http.Server.Request, _: *u32) !void {
    var target_buffer: [100]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buffer, "{s}", .{request.head.target});
    const method = request.head.method;
    var asked: [100]u8 = undefined;
    var asked_len: usize = 0;
    var origin: [100]u8 = undefined;
    var origin_len: usize = 0;
    var headers = request.iterateHeaders();
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "access-control-request-headers")) {
            @memcpy(asked[0..h.value.len], h.value);
            asked_len = h.value.len;
        }
        if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
            @memcpy(origin[0..h.value.len], h.value);
            origin_len = h.value.len;
        }
    }
    if (method == .PUT) {
        var buffer: [100]u8 = undefined;
        _ = try request.readerExpectNone(&buffer).discardRemaining();
    }
    const is_named = std.mem.eql(u8, target, "/named");
    const everyone = if (is_named) origin[0..origin_len] else "*";
    if (method == .OPTIONS) {
        if (std.mem.eql(u8, target, "/silent")) return request.respond("", .{ .keep_alive = false });
        const wanted = if (std.mem.eql(u8, target, "/sorted") and !std.mem.eql(u8, asked[0..asked_len], "x-a,x-b")) "none" else "X-B, x-a";
        return request.respond("", .{ .status = .no_content, .keep_alive = false, .extra_headers = &.{
            .{ .name = "access-control-allow-origin", .value = everyone },
            .{ .name = "access-control-allow-methods", .value = "PUT" },
            .{ .name = "access-control-allow-headers", .value = wanted },
            .{ .name = "access-control-allow-credentials", .value = if (is_named) "true" else "false" },
        } });
    }
    try request.respond(@tagName(method), .{ .keep_alive = false, .extra_headers = &.{
        .{ .name = "access-control-allow-origin", .value = everyone },
        .{ .name = "access-control-allow-credentials", .value = if (is_named) "true" else "false" },
    } });
}

test "requests to other origins ask first" {
    const h = try Harness.init();
    defer h.deinit();
    var sites: [2]Site = undefined;
    for (&sites) |*site| try site.listen(answerCors);
    defer for (&sites) |*site| site.stop();
    const url = try sites[0].url("/");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    const code = try std.fmt.allocPrint(gpa,
        \\var log = []; (async () => {{
        \\  const ask = async (path, init) => {{ try {{ log.push(await (await fetch("http://127.0.0.1:{d}" + path, init)).text()); }} catch (e) {{ log.push(e.name); }} }};
        \\  await ask("/silent", {{}}); await ask("/silent", {{ method: "PUT", body: "x" }}); await ask("/", {{ method: "PUT", body: "x" }}); await ask("/", {{ method: "DELETE" }});
        \\  await ask("/sorted", {{ headers: {{ "X-B": "1", "x-a": "2" }} }}); await ask("/", {{ headers: {{ "x-c": "1" }} }}); await ask("/", {{ headers: {{ "content-type": "application/json" }} }});
        \\  await ask("/", {{ method: "PUT", credentials: "include" }}); await ask("/named", {{ method: "PUT", credentials: "include" }}); await ask("/", {{ mode: "same-origin" }});
        \\  log.push("done"); }})()
    , .{sites[1].server.socket.address.getPort()});
    defer gpa.free(code);
    _ = try h.eval(code);
    try h.waitForLog();
    try h.expect("log.join()", "GET,TypeError,PUT,TypeError,GET,TypeError,TypeError,TypeError,PUT,TypeError,done");
}

test "moving images repaint only while they are in view" {
    const h = try Harness.init();
    defer h.deinit();
    const file = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/images/slow.gif", gpa, .unlimited);
    defer gpa.free(file);
    var buf: [4096]u8 = undefined;
    const url = try std.fmt.allocPrint(gpa, "data:image/gif;base64,{s}", .{std.base64.standard.Encoder.encode(&buf, file)});
    defer gpa.free(url);
    const html = try std.fmt.allocPrint(gpa,
        \\<!doctype html><body style="margin:0"><style>div{{width:8px;height:8px}}img{{display:block}}</style><img id=i src="{0s}"><div style="background:url({0s})"></div>
        \\<div style="background:image-set('none.png' type('image/x-none'), '{0s}' type('image/gif'), 'none.png' 1x, 'none.png' type('image/x-none'))"></div><picture><source type="image/x-none" srcset="none.png"><source type="image/webp" srcset="{0s}"><img></picture>
    , .{url});
    defer gpa.free(html);
    const page = try h.open(html, 8, 32);
    const engine = h.engine;
    var pixels: [8 * 32]u32 = @splat(0);
    var canvas: Canvas = .init(&pixels, 8, 32);
    var painter: Painter = .{ .canvas = &canvas, .lib = h.lib, .scale = 1, .stage = engine.stage.begin(engine.now()) };
    try painter.document(page.tree);
    for ([_]usize{ 0, 8, 16, 24 }) |y| try std.testing.expectEqual(0xFFFF0000, pixels[y * 8]);
    try std.testing.expect(engine.timeout().? > 50_000);
    try std.testing.expect(!engine.stage.hasNews(engine.now()));

    for (engine.stage.shown.items) |a| {
        a.started -= 60_000;
        a.seek(engine.now());
        a.due = engine.now();
    }
    try engine.turn();
    try std.testing.expect(page.has_new_frame);
    try std.testing.expect(engine.stage.next() == null);
    painter.stage = engine.stage.begin(engine.now());
    try painter.document(page.tree);
    for ([_]usize{ 0, 8, 16, 24 }) |y| try std.testing.expectEqual(0xFF0000FF, pixels[y * 8]);
    try std.testing.expect(engine.timeout().? > 50_000);
    try h.expect("var c = document.createElement('canvas').getContext('2d'); c.drawImage(i, 0, 0); c.getImageData(1, 1, 1, 1).data.join()", "255,0,0,255");

    painter.y = -100;
    painter.stage = engine.stage.begin(engine.now());
    try painter.document(page.tree);
    try std.testing.expectEqual(null, engine.stage.next());
}

const SocketServer = @import("../net/socket_server.zig");

test "web sockets and event streams behave like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    h.engine.quiet = true;
    var server: SocketServer = undefined;
    try server.start(gpa, io, "testdata/sockets", 0);
    defer server.stop();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/index.html", .{server.port()});
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.waitForLog();
    try h.expectFile("log.map(String).join(String.fromCharCode(10))", "testdata/sockets/expected.txt");
}

fn waitForSocketServer(h: ?*Harness, server: *SocketServer, wanted: []const u8) !void {
    for (0..2000) |_| {
        if (h) |x| try x.settle();
        server.mutex.lockUncancelable(io);
        defer server.mutex.unlock(io);
        if (std.mem.eql(u8, server.last_buffer[0..server.last_len], wanted)) {
            server.last_len = 0;
            return;
        }
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.NeverSeen;
}

test "web sockets are limited, and close when their page goes away" {
    const h = try Harness.init();
    var is_open = true;
    defer if (is_open) h.deinit();
    var server: SocketServer = undefined;
    try server.start(gpa, io, "testdata/sockets", 0);
    defer server.stop();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/frame.html", .{server.port()});
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.waitFor("s.readyState === 1 ? 'done' : ''");
    try std.testing.expectEqual(1, h.engine.channels.list.items.len);
    try h.load(.{ .url = url });
    try waitForSocketServer(h, &server, "88:03e9 end");

    _ = try h.eval(
        \\var log = [], watch = (s) => new Promise((r) => { s.onerror = () => log.push("error"); s.onclose = (e) => { log.push(e.code, e.wasClean); r(); }; });
        \\const huge = new WebSocket("/huge"); watch(huge).then(() => log.push("done"));
    );
    try h.waitForLog();
    try h.expect("log.join()", "error,1006,false,done");
    try waitForSocketServer(h, &server, "88:03f1 end");

    _ = try h.eval(
        \\log = []; const many = Array.from({ length: 300 }, () => new WebSocket("/raw")); let refused = 0, opened = 0;
        \\for (const x of many) { x.onclose = () => refused++; x.onopen = () => { if (++opened === 254) log.push("done"); }; }
    );
    try h.waitForLog();
    try h.expect("[opened, refused].join()", "254,46");
    _ = try h.eval("for (const x of many) x.close(); s.close(3000)");
    try h.waitFor("s.readyState === 3 && many.every((x) => x.readyState === 3) ? 'done' : ''");
    try std.testing.expectEqual(0, h.engine.channels.list.items.len);

    _ = try h.eval("var w = new WebSocket('/raw'), slow = new EventSource('/events/endless'), stuck = new WebSocket('/silent')");
    try h.waitFor("w.readyState === 1 && slow.readyState === 1 ? 'done' : ''");
    server.last_len = 0;
    h.deinit();
    is_open = false;
    try waitForSocketServer(null, &server, "88:03e9 end");
}

test "secure pages do not open insecure sockets, and none read files" {
    const h = try Harness.init();
    defer h.deinit();
    var server: SocketServer = undefined;
    try server.start(gpa, io, "testdata/sockets", 0);
    defer server.stop();
    const page = try h.open("<iframe id=f></iframe>", 100, 100);
    page.origin_url = "https://example.com/";
    const code = try std.fmt.allocPrint(gpa,
        \\var log = [], open = (W, u) => {{ try {{ return new W(u); }} catch (e) {{ log.push(e.name); }} }};
        \\open(WebSocket, "ws://example.com/"); open(f.contentWindow.WebSocket, "ws://127.example.com/"); open(WebSocket, "ws://[::2]/");
        \\const own = open(WebSocket, "ws://127.0.0.1:{d}/headers"), file = open(EventSource, "file:///etc/passwd"), plain = open(EventSource, "http://example.com/");
        \\own.onmessage = (e) => log.push("opened"); file.onerror = () => log.push("file " + file.readyState); plain.onerror = () => {{ log.push("plain " + plain.readyState); }};
    , .{server.port()});
    defer gpa.free(code);
    _ = try h.eval(code);
    try h.waitFor("log.length === 6 ? 'done' : ''");
    try h.expect("log.sort().join()", "SecurityError,SecurityError,SecurityError,file 2,opened,plain 2");
}

fn expectConsole(h: *Harness, path: []const u8, wanted: []const u8) !void {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(source);
    const html = try std.mem.concat(gpa, u8, &.{ "<!doctype html><script>const said=[];console.log=(...a)=>said.push(a.map(String).join(' '))</script>", source });
    defer gpa.free(html);
    _ = try h.open(html, 1000, 800);
    try h.expect("said.join(String.fromCharCode(10))", wanted);
}

test "ElementInternals behaves like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    try expectConsole(h, "testdata/internals.html", @embedFile("internals.txt"));
}

test "form validation behaves like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    try expectConsole(h, "testdata/validation.html", @embedFile("validation.txt"));
}

test "TextDecoder behaves like in other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    try expectConsole(h, "testdata/decoder.html", @embedFile("decoder.txt"));
    try h.expect("new TextDecoder('utf-16le').decode(new Uint16Array([60, 98, 62]))", "<b>");
}

test "points on the page map to places in the text" {
    const h = try Harness.init();
    defer h.deinit();
    try expectConsole(h, "testdata/caret.html", @embedFile("caret.txt"));
}

test "a captured pointer reports to its element" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<!doctype html><style>body{margin:0}div{width:50px;height:50px}</style><div id=a></div><div id=b></div>
        \\<script>const log=[];const mid=id=>{const r=document.getElementById(id).getBoundingClientRect();return [r.x+25,r.y+25].join()};
        \\for(const n of [a,b])for(const t of ['pointerdown','pointermove','pointerup','gotpointercapture','lostpointercapture'])n.addEventListener(t,e=>{log.push(n.id+t.slice(-6)+e.pointerId+e.pointerType);if(t=='pointerdown')n.setPointerCapture(e.pointerId)})</script>
    , 400, 300);
    try h.at("a");
    try h.input.press(.left);
    try h.input.move(25, 75);
    try h.expect("a.hasPointerCapture(1)+log.join()", "trueaermove1mouse,aerdown1mouse,aapture1mouse,aermove1mouse");
    _ = try h.eval("log.length=0");
    try h.input.release(.left);
    try h.input.move(25, 80);
    try h.expect("a.hasPointerCapture(1)+log.join()", "falseanterup1mouse,aapture1mouse,bermove1mouse");
}

test "clicking a label reaches a custom control and nested rules style it" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<!doctype html><style>x-f{display:block;width:50px;height:20px;&:state(on){color:rgb(1, 2, 3)}}</style><form id=f><label id=l>name <x-f id=x name=q></x-f></label><fieldset disabled><x-f id=y></x-f></fieldset></form>
        \\<script>const log=[];const mid=id=>{const r=document.getElementById(id).getBoundingClientRect();return [r.x+5,r.y+5].join()};
        \\customElements.define('x-f',class extends HTMLElement{static formAssociated=true;constructor(){super();this.i=this.attachInternals();this.onclick=e=>{log.push(this.id+e.isTrusted);this.i.setFormValue('v');this.i.states.add('on')}}})</script>
    , 400, 300);
    try h.click("l");
    try h.expect("log.join()+new URLSearchParams(new FormData(f))+getComputedStyle(x).color", "xtrueq=vrgb(1, 2, 3)");
    try h.click("y");
    try h.expect("log.join()", "");
}

test "a frame from another site cannot reach into the page, nor the page into it" {
    var site: Site = undefined;
    try site.start();
    defer site.stop();
    const h = try Harness.init();
    defer h.deinit();
    const url = try site.url("/frames/");
    defer gpa.free(url);
    try h.load(.{ .url = url });
    try h.waitForLog();
    const wanted = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/workers/frames/expected.txt", gpa, .limited(1 << 16));
    defer gpa.free(wanted);
    try h.expect("log.join('\\n')", std.mem.trimEnd(u8, wanted, "\n"));
}

test "frames without an address take the origin of the page that made them" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open("<iframe></iframe><iframe srcdoc='<iframe></iframe>'></iframe>", 100, 100);
    page.origin_url = "https://example.com/";
    try std.testing.expectEqual(2, page.children.items.len);
    for (page.children.items) |frame| {
        try std.testing.expectEqualStrings("https://example.com/", frame.ownUrl());
        for (frame.children.items) |inner| try std.testing.expectEqualStrings("https://example.com/", inner.ownUrl());
    }
}

test "names of properties live on while proxies and revivers run" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("", 100, 100);
    _ = try h.eval(
        \\const waste = () => { for (let i = 0; i < 40; i++) new Array(20000).fill(0).map((_, j) => "waste" + i + "/" + j); };
        \\let seen = [];
        \\const names = { ownKeys: () => Array.from({ length: 30 }, (_, i) => "name " + i), getOwnPropertyDescriptor(_, k) { if (seen.length % 10 === 0) waste(); seen.push(k); return { value: 1, configurable: true, enumerable: true }; } };
        \\const wanted = names.ownKeys().join();
    );
    try h.expect("Reflect.ownKeys(new Proxy(new Proxy({}, names), { ownKeys: () => [] })).length + '' + (seen.join() === wanted)", "0true");
    try h.expect("seen = []; JSON.parse('[0,0]', function (k, v) { if (k === '0') this[1] = new Proxy({}, names); return v; }); String(seen.slice(0, 30).join() === wanted)", "true");
}

test "eval that sees many variables gives back its memory" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open("", 100, 100);
    try h.expect("new Function(Array.from({ length: 300 }, (_, i) => `let v${i} = ${i};`).join('') + 'return eval(\"v299 + v1\")')()", "300");
}

test "small differences to other browsers" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.open(
        \\<!doctype html><style>body{margin:0;font:16px/20px sans-serif}</style>
        \\<div id=a>a</br>b</div>
        \\<p id=c><i></i><b></b></p><div id=d style="white-space:pre-line"></div><canvas id=e></canvas>
    , 400, 300);
    try h.expect("a.offsetHeight + a.innerHTML", "40a<br>b");
    try h.expect("c.firstChild.replaceWith(c.firstChild, 'x'); c.innerHTML", "<i></i>x<b></b>");
    try h.expect("c.firstChild.replaceWith(c.lastChild, 'y'); c.innerHTML", "<b></b>yx");
    try h.expect(
        \\["a \nb", "a\n\nb", "a \n \n b", " \n b", "a  c b"].map((t) => {
        \\  d.textContent = t; const r = document.createRange(), i = t.indexOf("b"); r.setStart(d.firstChild, i); r.setEnd(d.firstChild, i + 1);
        \\  const x = r.getBoundingClientRect(); return [x.left === 0, x.width > 5, Math.floor((x.top - d.getBoundingClientRect().top) / 20)].join(" ");
        \\}).join()
    , "true true 1,true true 2,true true 2,true true 1,false true 0");
    try h.expect(
        \\const x = e.getContext("2d"), p = new Path2D(); x.lineWidth = 4; x.rect(10, 10, 50, 50); p.rect(10, 10, 50, 50); x.scale(2, 1);
        \\[x.isPointInPath(30, 30), x.isPointInStroke(30, 30), x.isPointInStroke(11, 30), x.isPointInStroke(p, 20, 30), x.isPointInStroke(p, 10, 30)].join()
    , "true,false,true,true,false");
    try h.expect("Object.is(new Date(0).getTimezoneOffset(), -0) + '' + Object.hasOwn(Function.prototype, 'callee')", "falsefalse");
    try h.expect(
        \\const g = document.createElement("canvas").getContext("webgl"), g2 = document.createElement("canvas").getContext("webgl2");
        \\const vao = g.getExtension("OES_vertex_array_object"), v = vao.createVertexArrayOES(), u = g.createBuffer(), w = g2.createBuffer();
        \\vao.bindVertexArrayOES(v); g.bindBuffer(g.ARRAY_BUFFER, u); g2.bindBuffer(g2.COPY_READ_BUFFER, w); window.WebGLShaderPrecisionFormat = null;
        \\[vao.isVertexArrayOES(v), vao.isVertexArrayOES(u), g2.getParameter(g2.COPY_READ_BUFFER_BINDING) === w, g2.getParameter(g2.COPY_WRITE_BUFFER_BINDING), g2.getError(), g.getShaderPrecisionFormat(g.VERTEX_SHADER, g.HIGH_FLOAT).precision].join()
    , "true,false,true,,0,23");
}
