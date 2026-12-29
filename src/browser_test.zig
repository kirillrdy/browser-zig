const std = @import("std");
const Browser = @import("Browser.zig");
const Canvas = @import("Canvas.zig");
const Compositor = @import("fake_compositor.zig");
const Library = @import("font/Library.zig");
const Page = @import("Page.zig");
const Tab = @import("Tab.zig");
const TabStrip = @import("TabStrip.zig");
const keys = @import("keys.zig");
const net = @import("net.zig");
const wayland = @import("wayland.zig");
const Engine = @import("web/Engine.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const File = struct { []const u8, []const u8 };

const files = [_]File{
    .{ "/a", "<title>Page A</title><p>a<a id=link href=/b>next</a> <a id=blank href=/b target=_blank>blank</a> <a id=named href=/b target=side>named</a> <a id=opened href=/b target=_blank rel=opener>opened</a><input id=field><div style='height:3000px'>" },
    .{ "/clip.webm", @embedFile("media/test.webm") },
    .{ "/b", "<title>Page B</title><p>b" },
    .{ "/c", "<title>A very long title that cannot fit into any tab, \u{4e2d}\u{6587}\u{d55c}\u{ad6d}\u{c5b4} and more words</title>c<div style='height:2000px'>" },
    .{ "/frame", "<title>Frame</title><iframe name=inner src=/b></iframe>" },
    .{ "/coop", "<title>Apart</title>coop" },
    .{ "/icon", "<title>Icon</title><link rel=icon href=/icon.svg>icon" },
    .{ "/icon.svg", "<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16'><rect width='16' height='16' fill='#00ff00'/></svg>" },
    .{ "/busy", "<title>Busy</title><img src=/hang><script>new Worker(URL.createObjectURL(new Blob(['setInterval(()=>postMessage(1),5)'])));setInterval(()=>{},10);fetch('/hang');requestAnimationFrame(function f(){requestAnimationFrame(f)});const f=document.createElement('iframe');f.src='/hang';document.documentElement.append(f)</script>busy" },
    .{ "/big", "<title>Big</title><script>globalThis.kept=[];for(let i=0;i<200;i++)kept.push(new Array(5000).fill(i+.5));const m=new Uint8Array(4000000).fill(1)</script>big" },
};

const Site = struct {
    server: std.Io.net.Server,
    serving: std.Io.Future(void),
    held: std.ArrayList(std.Io.net.Stream) = .empty,
    is_stopping: std.atomic.Value(bool) = .init(false),

    fn start(s: *Site) !void {
        s.* = .{ .server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}), .serving = undefined };
        s.serving = try io.concurrent(serve, .{s});
    }

    fn stop(s: *Site) void {
        s.is_stopping.store(true, .seq_cst);
        s.serving.cancel(io);
        for (s.held.items) |x| x.close(io);
        s.held.deinit(gpa);
        s.server.deinit(io);
    }

    fn serve(s: *Site) void {
        while (!s.is_stopping.load(.seq_cst)) {
            const stream = s.server.accept(io) catch return;
            var in: [4096]u8 = undefined;
            var out: [4096]u8 = undefined;
            var reader = stream.reader(io, &in);
            var writer = stream.writer(io, &out);
            var http: std.http.Server = .init(&reader.interface, &writer.interface);
            if (answer(&http) catch false) s.held.append(gpa, stream) catch stream.close(io) else stream.close(io);
        }
    }

    fn answer(http: *std.http.Server) !bool {
        var request = try http.receiveHead();
        const target = request.head.target;
        const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
        if (std.mem.eql(u8, path, "/hang")) return true;
        for (files) |f| if (std.mem.eql(u8, f[0], path)) {
            const kind: std.http.Header = .{ .name = "content-type", .value = if (std.mem.endsWith(u8, path, ".svg")) "image/svg+xml" else if (std.mem.endsWith(u8, path, ".webm")) "video/webm" else "text/html" };
            const cookie: std.http.Header = .{ .name = "set-cookie", .value = "seen=1; Max-Age=1000; Path=/" };
            const policy: std.http.Header = .{ .name = "cross-origin-opener-policy", .value = "same-origin" };
            const all = [_]std.http.Header{ kind, cookie, policy };
            try request.respond(f[1], .{ .keep_alive = false, .extra_headers = all[0..if (std.mem.eql(u8, path, "/coop")) 3 else 2] });
            return false;
        };
        try request.respond("missing", .{ .status = .not_found, .keep_alive = false });
        return false;
    }
};

const Rig = struct {
    site: Site,
    compositor: Compositor,
    window: *wayland.Window,
    environ: std.process.Environ.Map,
    client: net.Pool,
    lib: *Library,
    engine: *Engine,
    browser: Browser,
    wake: std.posix.fd_t,
    x: f32 = 0,
    y: f32 = 0,

    fn init(width: u32, height: u32) !*Rig {
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.environ = .init(gpa);
        r.lib = Library.init(gpa, io, &r.environ) catch return error.SkipZigTest;
        r.client = .init(gpa, io);
        try r.site.start();
        try r.compositor.start(gpa, io);
        r.window = try r.compositor.openWindow(width, height);
        r.wake = try Browser.newWake();
        r.engine = try .create(gpa, io, &r.client, r.lib, r.wake);
        r.browser = .init(r.engine, r.window);
        r.x = 0;
        r.y = 0;
        return r;
    }

    fn deinit(r: *Rig) void {
        r.browser.deinit();
        r.engine.destroy();
        r.window.close();
        r.compositor.stop();
        r.site.stop();
        r.lib.deinit();
        r.client.deinit();
        r.environ.deinit();
        _ = std.os.linux.close(r.wake);
        gpa.destroy(r);
    }

    fn step(r: *Rig) !void {
        const one: u64 = 1;
        _ = std.os.linux.write(r.wake, std.mem.asBytes(&one), 8);
        try r.browser.step();
        try std.testing.expect(!r.compositor.is_broken);
    }

    fn settle(r: *Rig) !void {
        for (0..3000) |i| {
            if (r.browser.quit) return;
            try r.step();
            const is_loading = for (r.browser.tabs.items) |t| {
                if (t.isLoading() or t.core.navigation != null) break true;
            } else false;
            if (!is_loading and i > 6) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NeverSettled;
    }

    fn openPath(r: *Rig, path: []const u8) !void {
        const url = try r.address("127.0.0.1", path);
        defer gpa.free(url);
        try r.browser.openUrl(url);
        try r.settle();
    }

    fn address(r: *Rig, host: []const u8, path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(gpa, "http://{s}:{d}{s}", .{ host, r.site.server.socket.address.getPort(), path });
    }

    fn press(r: *Rig, m: wayland.Modifiers, code: u32) !void {
        r.compositor.modifiers(m);
        r.compositor.key(code, true);
        r.compositor.key(code, false);
        r.compositor.modifiers(.{});
        try r.settle();
    }

    fn letter(r: *Rig, m: wayland.Modifiers, c: u8) !void {
        for (2..60) |code| if (keys.character(@intCast(code), false) == c) return r.press(m, @intCast(code));
        unreachable;
    }

    fn write(r: *Rig, text: []const u8) !void {
        for (text) |c| try r.letter(.{}, c);
    }

    fn clickAt(r: *Rig, x: f32, y: f32, code: u32, m: wayland.Modifiers) !void {
        if (r.x == 0) r.compositor.enter(x, y);
        r.compositor.move(x, y);
        r.x = x;
        r.compositor.modifiers(m);
        r.compositor.button(code, true);
        r.compositor.button(code, false);
        r.compositor.modifiers(.{});
        try r.settle();
    }

    fn clickTab(r: *Rig, i: usize, code: u32) !void {
        try r.clickAt(r.browser.strip.left(i) + 15, 20, code, .{});
    }

    fn click(r: *Rig, id: []const u8, code: u32, m: wayland.Modifiers) !void {
        const found = try r.print("(()=>{{const q=document.getElementById('{s}').getBoundingClientRect();return [q.x+3,q.y+3].join()}})()", .{id});
        const x, const y = std.mem.cutScalar(u8, found, ',').?;
        try r.clickAt(try std.fmt.parseFloat(f32, x), try std.fmt.parseFloat(f32, y) + Browser.chrome_height, code, m);
    }

    fn evalIn(r: *Rig, i: usize, code: []const u8) ![]const u8 {
        r.engine.vm.enterNative();
        r.engine.enter(r.browser.tabs.items[i].core.page.?);
        const v = r.engine.vm.evaluate(code, "test") catch |err| {
            if (err != error.JsException) return err;
            return r.engine.describe(r.engine.vm.exception, 0);
        };
        const out = try r.engine.describe(v, 0);
        try r.engine.checkpoint();
        return out;
    }

    fn eval(r: *Rig, code: []const u8) ![]const u8 {
        return r.evalIn(r.browser.active, code);
    }

    fn print(r: *Rig, comptime format: []const u8, args: anytype) ![]const u8 {
        const code = try std.fmt.allocPrint(gpa, format, args);
        defer gpa.free(code);
        return r.eval(code);
    }

    fn expectIn(r: *Rig, i: usize, code: []const u8, wanted: []const u8) !void {
        errdefer std.debug.print("in tab {d}: {s}\n", .{ i, code });
        try std.testing.expectEqualStrings(wanted, try r.evalIn(i, code));
    }

    fn expect(r: *Rig, code: []const u8, wanted: []const u8) !void {
        return r.expectIn(r.browser.active, code, wanted);
    }

    fn waitIn(r: *Rig, i: usize, code: []const u8, wanted: []const u8) !void {
        for (0..3000) |_| {
            if (std.mem.eql(u8, try r.evalIn(i, code), wanted)) return;
            try r.step();
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return r.expectIn(i, code, wanted);
    }

    fn expectTabs(r: *Rig, wanted: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (r.browser.tabs.items, 0..) |t, i| {
            const url = if (t.page()) |p| p.url else "?";
            if (i > 0) try out.append(gpa, ' ');
            if (i == r.browser.active) try out.append(gpa, '*');
            try out.appendSlice(gpa, url[(std.mem.findScalarLast(u8, url, '/') orelse 0)..]);
        }
        try std.testing.expectEqualStrings(wanted, out.items);
    }

    fn activated(r: *Rig) void {
        r.engine.activated_at = r.engine.now();
        r.engine.tabs.activated_by = 0;
    }

    fn picture(r: *Rig, name: []const u8) !void {
        r.browser.needs_paint = true;
        for (0..4) |_| {
            try r.step();
            try io.sleep(.fromMilliseconds(3), .awake);
        }
        const folder = std.testing.environ.getPosix("BROWSER_PICTURES") orelse return;
        r.compositor.mutex.lockUncancelable(io);
        defer r.compositor.mutex.unlock(io);
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.png", .{ folder, name });
        defer gpa.free(path);
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        const canvas: Canvas = .init(r.compositor.shown.items, r.compositor.width, r.compositor.height);
        try canvas.writePng(gpa, &writer.interface);
        try writer.interface.flush();
    }
};

const ctrl: wayland.Modifiers = .{ .ctrl = true };
const ctrl_shift: wayland.Modifiers = .{ .ctrl = true, .shift = true };

test "browser tabs: shortcuts open, switch, close and reopen" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    for ([_][]const u8{ "/a", "/b", "/c" }) |path| try r.openPath(path);
    try r.expectTabs("*/a /b /c");
    try r.press(ctrl, keys.tab);
    try r.expectTabs("/a */b /c");
    try r.press(ctrl_shift, keys.tab);
    try r.press(ctrl_shift, keys.tab);
    try r.expectTabs("/a /b */c");
    try r.press(ctrl, keys.page_down);
    try r.expectTabs("*/a /b /c");
    try r.press(ctrl, keys.page_up);
    try r.letter(ctrl, '2');
    try r.expectTabs("/a */b /c");
    try r.letter(ctrl, '7');
    try r.expectTabs("/a */b /c");
    try r.letter(ctrl, '9');
    try r.expectTabs("/a /b */c");
    try std.testing.expect(std.mem.startsWith(u8, r.compositor.title.items, "A very long title"));
    _ = try r.eval("scrollTo(0,500)");
    try r.letter(ctrl, 'w');
    try r.expectTabs("/a */b");
    try r.letter(ctrl_shift, 't');
    try r.expectTabs("/a /b */c");
    try r.waitIn(2, "String(scrollY)", "500");
    try r.picture("three");
    try r.letter(ctrl, 't');
    try std.testing.expectEqual(4, r.browser.tabs.items.len);
    try std.testing.expect(r.browser.current().?.address_focused);
    try r.picture("new");
    const url = try r.address("127.0.0.1", "/b");
    defer gpa.free(url);
    try r.write("half");
    try r.press(ctrl, keys.tab);
    try r.expectTabs("*/a /b /c about:home");
    try r.press(ctrl_shift, keys.tab);
    try std.testing.expectEqualStrings("half", r.browser.current().?.address.text.items);
    for (0..4) |_| try r.press(.{}, keys.backspace);
    try r.browser.current().?.address.set(gpa, url);
    try r.press(.{}, keys.enter);
    try r.expectTabs("/a /b /c */b");
    try r.press(.{ .alt = true }, keys.left);
    try r.expectTabs("/a /b /c *about:home");
    for (0..4) |_| try r.letter(ctrl, 'w');
    try std.testing.expect(r.browser.quit);
}

test "browser tabs: the page cannot take the browser's shortcuts" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.openPath("/b");
    _ = try r.eval("log=[];for(const t of ['keydown','keyup','keypress'])addEventListener(t,e=>{log.push(e.key);e.preventDefault();e.stopImmediatePropagation()},true)");
    try r.press(ctrl, keys.tab);
    try r.expectTabs("/a */b");
    try r.expectIn(0, "log.join()", "");
    try r.letter(ctrl, '1');
    try r.letter(ctrl, 't');
    try std.testing.expectEqual(3, r.browser.tabs.items.len);
    try r.letter(ctrl, 'w');
    try r.letter(ctrl, '1');
    try r.letter(ctrl, 'w');
    try r.expectTabs("*/b");
}

test "browser tabs: the mouse works on the strip" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    for ([_][]const u8{ "/a", "/b", "/c" }) |path| try r.openPath(path);
    try r.clickTab(2, keys.button_left);
    try r.expectTabs("/a /b */c");
    try r.clickTab(0, keys.button_middle);
    try r.expectTabs("/b */c");
    try r.clickAt(r.browser.strip.left(0) + r.browser.strip.tabWidth() - 16, 18, keys.button_left, .{});
    try r.expectTabs("*/c");
    try r.clickAt(r.browser.strip.newLeft() + 15, 18, keys.button_left, .{});
    try r.expectTabs("/c *about:home");
    for (0..30) |_| try r.letter(ctrl, 't');
    try r.picture("many");
    const strip = &r.browser.strip;
    const before = strip.offset;
    try std.testing.expect(before > 0);
    r.compositor.move(300, 18);
    r.compositor.scroll(-3);
    try r.settle();
    try std.testing.expect(strip.offset < before);
    try r.clickAt(5, 18, keys.button_middle, .{});
    try std.testing.expectEqual(31, r.browser.tabs.items.len);
    try r.letter(ctrl, '1');
    try std.testing.expectEqual(0, strip.offset);
    try r.expectTabs("*/c" ++ rest);
}

const rest = blk: {
    var out: []const u8 = "";
    for (0..30) |_| out = out ++ " about:home";
    break :blk out;
};

test "browser tabs: links open tabs beside their page" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.openPath("/c");
    try r.click("link", keys.button_middle, .{});
    try r.expectTabs("*/a /b /c");
    try r.click("link", keys.button_left, ctrl);
    try r.expectTabs("*/a /b /b /c");
    try r.click("link", keys.button_left, ctrl_shift);
    try r.expectTabs("/a /b /b */b /c");
    try r.expect("[opener,history.length].join()", ",1");
    try r.letter(ctrl, 'w');
    try r.expectTabs("*/a /b /b /c");
    try r.click("blank", keys.button_left, .{});
    try r.expectTabs("/a /b /b */b /c");
    try r.expect("String(opener)", "null");
    try r.letter(ctrl, '1');
    try r.click("opened", keys.button_left, .{});
    try r.expect("opener.document.title", "Page A");
    try r.letter(ctrl, '1');
    try r.click("named", keys.button_left, .{});
    try r.expect("name+opener.location.pathname", "side/a");
    const count = r.browser.tabs.items.len;
    try r.letter(ctrl, '1');
    try r.click("named", keys.button_left, .{});
    try std.testing.expectEqual(count, r.browser.tabs.items.len);
    try r.letter(ctrl, '1');
    _ = try r.eval("document.getElementById('link').onclick=e=>e.preventDefault()");
    try r.click("link", keys.button_left, ctrl);
    try std.testing.expectEqual(count, r.browser.tabs.items.len);
    try r.click("link", keys.button_left, .{});
    try r.expectTabs("*/a /b /b /b /b /b /c");
}

test "browser tabs: each keeps its own state" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.openPath("/c");
    try r.click("field", keys.button_left, .{});
    try r.write("typed");
    _ = try r.eval("log=[];for(const t of ['focus','blur'])addEventListener(t,e=>log.push(t+(e.target.id??'')),true);document.addEventListener('visibilitychange',e=>log.push(document.visibilityState+document.hidden+document.hasFocus()));scrollTo(0,700)");
    try r.letter(ctrl, '=');
    const zoom = r.browser.current().?.zoom;
    const scroll = try gpa.dupe(u8, try r.eval("String(scrollY)"));
    defer gpa.free(scroll);
    try r.letter(ctrl, '2');
    try std.testing.expectEqual(1, r.browser.current().?.zoom);
    try r.write("x");
    try r.expectIn(0, "log.join()", "blurfield,blur,hiddentruefalse");
    try r.letter(ctrl, '1');
    try r.expect("log.join()", "blurfield,blur,hiddentruefalse,focusfield,focus,visiblefalsetrue");
    try std.testing.expectEqual(zoom, r.browser.current().?.zoom);
    try r.expect("String(scrollY)", scroll);
    try r.write("more");
    try r.expect("field.value+document.activeElement.id", "typedmorefield");
}

test "browser tabs: window.open follows the opener rules" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.expect("String(window.open('/b'))", "null");
    try std.testing.expectEqual(1, r.browser.tabs.items.len);
    r.activated();
    try r.expect("w=open('/b','pop');[w.closed,w===w.window,w.opener===window,w.location.href,w.document.body.innerHTML,w.name,String(open('/b'))].join()", "false,true,true,about:blank,,pop,null");
    try r.settle();
    try r.expectTabs("/a */b");
    try r.expectIn(0, "[w.document.title,w.closed,w.location.pathname,w instanceof Object,Object.keys(w).includes('name')].join()", "Page B,false,/b,false,true");
    try r.expect("[opener.document.title,opener.w===window,name,history.length].join()", "Page A,true,pop,1");
    _ = try r.evalIn(0, "got=[];addEventListener('message',e=>got.push([e.data,e.origin==location.origin,e.source===w].join()))");
    _ = try r.eval("opener.postMessage('hi','*');opener.postMessage('no','http://elsewhere.test');opener.postMessage('same')");
    try r.waitIn(0, "got.join(';')", "hi,true,true;same,true,true");
    try r.expect("try{opener.postMessage(1,'nonsense')}catch(e){e.name}", "SyntaxError");
    _ = try r.evalIn(0, "w.close()");
    try r.expectIn(0, "String(w.closed)", "true");
    try r.settle();
    try r.expectTabs("*/a");
    try r.expect("[w.closed,w.document,w.opener,w.length].join()", "true,,,0");
    r.activated();
    try r.expect("String(open('/b','','noopener'))", "null");
    try r.settle();
    try r.expectTabs("/a */b");
    try r.expect("[opener,name].join()", ",");
    _ = try r.eval("close()");
    try r.settle();
    try r.expectTabs("*/a");
    try r.openPath("/b");
    _ = try r.eval("history.pushState(1,'','/b?2');close()");
    try r.settle();
    try std.testing.expectEqual(2, r.browser.tabs.items.len);
}

test "browser tabs: other sites see only a few properties" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    r.activated();
    const url = try r.address("localhost", "/frame");
    defer gpa.free(url);
    _ = try r.print("w=open('{s}');w.opener.secret=5;first=w.document;0", .{url});
    try r.settle();
    try r.expectTabs("/a */frame");
    try r.expect("tryIt=f=>{try{return String(f())}catch(e){return e.name}};[()=>opener.document,()=>opener.secret,()=>opener.location.href,()=>{opener.x=1},()=>delete opener.x,()=>opener.location.assign,()=>opener.eval,()=>opener.constructor,()=>opener.localStorage,()=>Object.getOwnPropertyDescriptor(opener,'secret'),()=>opener.name].map(tryIt).join()", "SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError");
    try r.expect("[opener.closed,opener.length,opener.self===opener,opener.then,Object.prototype.toString.call(opener),typeof opener.postMessage,opener.postMessage instanceof Function,opener.close.constructor===Function,opener.top===opener].join()", "false,0,true,,[object Object],function,true,true,true");
    try r.expectIn(0, "tryIt=f=>{try{return String(f())}catch(e){return e.name}};[()=>w.document,()=>w[0].document,()=>w[1],()=>w.length,()=>w.frames===w,()=>w.location.replace.name].map(tryIt).join()", "SecurityError,SecurityError,SecurityError,1,true,replace");
    _ = try r.evalIn(0, "got=[];addEventListener('message',e=>got.push([e.data,e.origin.includes('localhost'),e.source===w].join()));0");
    _ = try r.eval("opener.postMessage(1,location.origin);opener.postMessage(2,'*');opener.postMessage(3)");
    try r.waitIn(0, "got.join(';')", "2,true,true");
    _ = try r.eval("opener.location='javascript:document.title=\"stolen\"'");
    try r.settle();
    try r.expectIn(0, "document.title", "Page A");
    _ = try r.evalIn(0, "w.location='/b'");
    try r.settle();
    try r.expect("location.pathname+location.hostname+opener.document.title", "/b127.0.0.1Page A");
    _ = try r.eval("opener=null");
    try r.expect("String(opener)", "null");
    _ = try r.eval("location='/c'");
    try r.settle();
    try r.expect("String(opener)", "null");
}

test "browser tabs: hidden pages slow down but keep loading" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.openPath("/b");
    try r.openPath("/icon");
    try r.expectIn(1, "[document.title,document.readyState,document.visibilityState].join()", "Page B,complete,hidden");
    const count = "n=0;q=0;setInterval(()=>n++,10);requestAnimationFrame(function f(){q++;requestAnimationFrame(f)});0";
    _ = try r.evalIn(0, count);
    _ = try r.evalIn(1, count);
    const start = r.engine.now();
    while (r.engine.now() - start < 2300) {
        try r.step();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try r.expectIn(0, "[n>100,q>50].join()", "true,true");
    try r.expectIn(1, "[n>0&&n<4,q].join()", "true,0");
    try r.letter(ctrl, '2');
    _ = try r.eval("n=0;0");
    try r.waitIn(1, "[n>30,q>10].join()", "true,true");
    try r.waitIn(0, "String(document.hidden)", "true");
    const t = r.browser.tabs.items[2];
    for (0..500) |_| {
        if (t.icon() != null) break;
        try r.step();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try r.picture("icon");
    r.compositor.mutex.lockUncancelable(io);
    defer r.compositor.mutex.unlock(io);
    const x: usize = @trunc(r.browser.strip.left(2) + 18);
    try std.testing.expectEqual(0x00FF00, r.compositor.shown.items[18 * r.compositor.width + x] & 0xFFFFFF);
}

test "browser tabs: closing frees everything with work in flight" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    const url = try r.address("127.0.0.1", "/busy");
    defer gpa.free(url);
    for (0..12) |i| {
        try r.browser.openUrl(url);
        for (0..i * 4) |_| {
            try r.step();
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        try r.browser.activate(1);
        try r.step();
        try r.browser.closeTab(1);
    }
    try std.testing.expectEqual(1, r.browser.tabs.items.len);
    try collected(r);
    // Work in flight has ended by the second time, but what is left on the stack can still keep a page.
    r.browser.collect_at = 0;
    try collected(r);
    try r.expectTabs("*/a");
    try std.testing.expect(r.engine.pages.items.len <= 2);
}

fn collected(r: *Rig) !void {
    for (0..6000) |_| {
        try r.step();
        if (r.browser.collect_at == null) return;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.NeverCollected;
}

test "browser tabs: memory comes back after closing many" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    var after: [3]usize = undefined;
    for (&after) |*x| {
        for (0..8) |_| try r.openPath("/big");
        const full = r.engine.vm.heap.allocated;
        for (0..8) |_| try r.browser.closeTab(1);
        try collected(r);
        x.* = r.engine.vm.heap.allocated;
        try std.testing.expect(x.* * 3 < full);
        try std.testing.expect(r.engine.pages.items.len <= 2);
    }
    try std.testing.expect(after[2] < after[0] + after[0] / 10);
}

test "browser tabs: clearing asks first and only touches the site" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    const url = try r.address("localhost", "/b");
    defer gpa.free(url);
    try r.browser.openUrl(url);
    try r.settle();
    for (0..2) |i| _ = try r.evalIn(i, "localStorage.k='v';sessionStorage.s='t';0");
    try r.press(ctrl_shift, keys.delete);
    try r.picture("clear");
    try r.write("x");
    try r.press(.{}, keys.esc);
    try r.expect("[localStorage.k,sessionStorage.s,document.cookie].join()", "v,t,seen=1");
    try r.press(ctrl_shift, keys.delete);
    try r.press(.{}, keys.enter);
    try r.picture("cleared");
    try r.expect("[localStorage.k,sessionStorage.s,document.cookie].join()", ",,");
    try r.expectIn(1, "[localStorage.k,sessionStorage.s,document.cookie].join()", "v,t,seen=1");
}

test "browser tabs: session storage stays in its tab" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.openPath("/b");
    _ = try r.eval("sessionStorage.k='one';0");
    try r.expectIn(1, "String(sessionStorage.k)", "undefined");
    r.activated();
    _ = try r.eval("w=open('/b');0");
    try r.settle();
    try r.expect("sessionStorage.k", "one");
    _ = try r.eval("sessionStorage.k='two';0");
    try r.expectIn(0, "sessionStorage.k", "one");
}

test "browser tabs: random use never breaks" {
    const r = try Rig.init(700, 400);
    defer r.deinit();
    const seed: u64 = if (std.testing.environ.getPosix("BROWSER_SEED")) |s| try std.fmt.parseInt(u64, s, 10) else 1;
    const steps: usize = if (std.testing.environ.getPosix("BROWSER_STEPS")) |s| try std.fmt.parseInt(usize, s, 10) else 400;
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    try r.openPath("/a");
    const is_harsh = std.testing.environ.getPosix("BROWSER_STRESS") != null;
    r.compositor.enter(5, 200);
    for (0..steps) |_| {
        try act(r, random);
        if (is_harsh) r.browser.collect_at = 0;
        for (0..random.uintLessThan(usize, 6)) |_| if (!r.browser.quit) try r.step();
        if (r.browser.quit) {
            r.browser.quit = false;
            r.compositor.modifiers(.{});
            const url = try r.address("127.0.0.1", "/a");
            defer gpa.free(url);
            try r.browser.openUrl(url);
        }
        const n = r.browser.tabs.items.len;
        try std.testing.expect(r.browser.active < n);
        for (r.browser.tabs.items, 0..) |t, i| try std.testing.expectEqual(i == r.browser.active, t.core.is_visible);
        try std.testing.expectEqual(r.browser.current().?.core.page, r.engine.top);
    }
    while (r.browser.tabs.items.len > 1) try r.browser.closeTab(0);
    r.browser.collect_at = 0;
    try collected(r);
    var kept: usize = 0;
    for (r.engine.pages.items) |p| kept += @intFromBool(p.detached);
    try std.testing.expect(kept <= 8);
}

fn act(r: *Rig, random: std.Random) !void {
    const b = &r.browser;
    const c = &r.compositor;
    const n = b.tabs.items.len;
    const i = random.uintLessThan(usize, n);
    switch (random.uintLessThan(u8, 14)) {
        0, 1 => {
            if (n > 25) return b.closeTab(i);
            const url = try r.address(if (random.boolean()) "127.0.0.1" else "localhost", files[random.uintLessThan(usize, files.len)][0]);
            defer gpa.free(url);
            try b.openUrl(url);
        },
        2 => try b.closeTab(i),
        3 => try b.activate(i),
        4, 5 => {
            const url = try r.address("127.0.0.1", files[random.uintLessThan(usize, files.len)][0]);
            defer gpa.free(url);
            try b.tabs.items[i].navigate(.{ .url = url }, .push);
        },
        6 => {
            const code = ([_]u32{ 20, 17, keys.tab, keys.page_down, 3, 10, 38, 19, keys.delete, keys.esc, keys.enter, keys.f5 })[random.uintLessThan(usize, 12)];
            c.modifiers(.{ .ctrl = random.uintLessThan(u8, 4) > 0, .shift = random.boolean() });
            c.key(code, true);
            c.key(code, false);
        },
        7, 8, 9 => {
            c.modifiers(.{ .ctrl = random.boolean(), .shift = random.uintLessThan(u8, 4) == 0 });
            c.move(@floatFromInt(random.uintLessThan(u32, 700)), @floatFromInt(random.uintLessThan(u32, if (random.boolean()) 34 else 400)));
            const code = ([_]u32{ keys.button_left, keys.button_middle, keys.button_right })[random.uintLessThan(usize, 3)];
            c.button(code, true);
            if (random.uintLessThan(u8, 5) > 0) c.button(code, false);
            if (random.boolean()) c.scroll(random.intRangeAtMost(i32, -3, 3));
        },
        10 => try b.tabs.items[i].go(if (random.boolean()) -1 else 1),
        11 => if (b.tabs.items[i].core.page != null) {
            r.activated();
            const codes = [_][]const u8{
                "w=open('/b','x');0",                   "w=open('/frame');0",               "globalThis.w?.close();0",           "globalThis.w?.focus();0",
                "opener?.close();0",                    "close();0",                        "location='/c';0",                   "open('/busy','inner');0",
                "globalThis.w&&w.postMessage(1,'*');0", "sessionStorage.k=Math.random();0", "globalThis.w&&(w.location='/a');0", "document.body?.append(document.createElement('iframe'));0",
            };
            _ = try r.evalIn(i, codes[random.uintLessThan(usize, codes.len)]);
        },
        12 => b.collect_at = 0,
        else => try b.tabs.items[i].reload(.no_cache),
    }
}

test "browser tabs: a window from another tab survives every operation" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    _ = try r.eval("t=f=>{try{const v=f();return typeof v=='symbol'?'symbol':String(v)}catch(e){return e.name}};0");
    const same = try r.address("127.0.0.1", "/b");
    defer gpa.free(same);
    const other = try r.address("localhost", "/b");
    defer gpa.free(other);
    const code =
        \\plain=Object.create(null);read=o=>o.document;for(let i=0;i<200;i++)read(plain);
        \\results=[()=>Object.defineProperty(w,'z',{value:1}),()=>Object.defineProperty(w,'document',{get(){return 1}}),()=>Object.defineProperty(w,'title',{get(){return 1},configurable:true}),
        \\()=>Object.getOwnPropertyDescriptor(w,'location'),()=>Object.getOwnPropertyDescriptor(w,'close')?.value===undefined,()=>'document' in w,()=>'closed' in w,()=>Reflect.ownKeys(w).length>0,()=>Object.keys(w).length>0,()=>{for(const k in w);return 'ok'},
        \\()=>Object.setPrototypeOf(w,{a:1}),()=>Object.getPrototypeOf(w),()=>Object.freeze(w),()=>JSON.stringify(w)?.length>0,()=>structuredClone(w),()=>w+'',()=>[w].concat(w).length,()=>w instanceof w,()=>{with(w){return closed}},()=>new Proxy(w,{}).closed,()=>Object.assign({},w),()=>({...w}).closed,
        \\()=>w[0],()=>w[-1],()=>w[4e9],()=>w[Symbol.iterator],()=>read(w)===undefined,()=>Reflect.set(w,'closed',1),()=>addEventListener.call(w,'x',()=>{}),()=>getComputedStyle.call(w,document.body),()=>w.postMessage(w,'*'),()=>w.postMessage({w},'*'),()=>Promise.resolve(w),()=>w==w.window,()=>new MessageEvent('x',{source:w}).source===w,()=>new UIEvent('x',{view:w}),()=>fetch.call(w,'/b'),()=>w.location=='',()=>w.location.x,()=>Object.keys(w.location),()=>{w.location.x=1},()=>!!Object.defineProperty(w.location,'q',{get(){}}),()=>w.close.call(null),()=>w.closed].map(t).join('|')
    ;
    for ([_][]const u8{ same, other }, [_][]const u8{ same_results, other_results }) |url, wanted| {
        r.activated();
        _ = try r.print("w=open('{s}');0", .{url});
        try r.settle();
        try r.letter(ctrl, '1');
        const got = try r.eval(code);
        std.testing.expectEqualStrings(wanted, got) catch |err| {
            std.debug.print("{s}\n", .{got});
            return err;
        };
        try r.settle();
        try r.expectTabs("*/a");
        _ = try r.eval(code);
    }
}

const same_results = "[object Window]|TypeError|TypeError|[object Object]|false|true|true|true|true|ok|TypeError|null|TypeError|TypeError|DataCloneError|[object Window]|2|TypeError|false|false|[object Object]|false|undefined|undefined|undefined|undefined|false|true|undefined|[object CSSStyleDeclaration]|DataCloneError|DataCloneError|[object Promise]|true|true|[object UIEvent]|[object Promise]|false|undefined||undefined|true|undefined|true";
const other_results = "SecurityError|SecurityError|SecurityError|[object Object]|false|SecurityError|true|true|true|ok|TypeError|null|TypeError|SecurityError|DataCloneError|SecurityError|2|TypeError|SecurityError|false|[object Object]|false|SecurityError|SecurityError|SecurityError|SecurityError|SecurityError|SecurityError|TypeError|[object CSSStyleDeclaration]|DataCloneError|DataCloneError|[object Promise]|true|true|[object UIEvent]|[object Promise]|SecurityError|SecurityError||SecurityError|SecurityError|undefined|true";

test "browser tabs: pages from the web cannot reach files" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    const try_all =
        \\async function tries(g){const out=[];const u='file:///etc/hostname';
        \\try{await g.fetch(u);out.push('fetched')}catch{out.push('refused')}
        \\await new Promise(done=>{const x=new g.XMLHttpRequest();x.onload=()=>{out.push('loaded');done()};x.onerror=()=>{out.push('refused');done()};try{x.open('GET',u);x.send()}catch{out.push('refused');done()}});
        \\const f=g.document.createElement('iframe');f.src=u;g.document.documentElement.append(f);await new Promise(d=>setTimeout(d,200));let t='';try{t=f.contentDocument.body.textContent}catch{}out.push(t.length>2?'read':'empty');return out.join()}
    ;
    _ = try r.eval(try_all);
    _ = try r.eval("done=[];f=document.createElement('iframe');document.body.append(f);tries(window).then(x=>done.push(x));tries(f.contentWindow).then(x=>done.push(x));0");
    try r.waitIn(0, "String(done.length)", "2");
    try r.expect("done.join(';')", "refused,refused,empty;refused,refused,empty");
    r.activated();
    try r.expect("String(open('file:///etc/hostname'))+open('about:home')+open('data:text/html,x')", "nullnullnull");
    _ = try r.eval("w=open('');done=[];tries(w).then(x=>done.push(x));0");
    try r.waitIn(0, "done.join()", "refused,refused,empty");
}

test "browser tabs: an isolated page loses its opener" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    r.activated();
    _ = try r.eval("w=open('/coop','kept');0");
    try r.settle();
    try r.expect("[opener,name].join()", ",");
    try r.expectIn(0, "[w.closed,w.document].join()", "true,");
}

test "browser tabs: a hidden tab plays on" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    try r.openPath("/b");
    _ = try r.eval("n=0;v=document.createElement('video');v.src='/clip.webm';document.body.append(v);v.onplaying=()=>setInterval(()=>n++,10);0");
    r.activated();
    _ = try r.eval("v.play();0");
    try r.waitIn(0, "String(v.currentTime>0)", "true");
    try r.letter(ctrl, '2');
    try r.expectIn(0, "v.ended+''+document.hidden", "falsetrue");
    const page = r.browser.tabs.items[0].core.page.?;
    try std.testing.expect(page.is_throttled);
    page.players.items[0].player.has_sound = true;
    try r.step();
    try std.testing.expect(!page.is_throttled);
    page.players.items[0].player.has_sound = false;
    try r.waitIn(0, "String(v.ended)", "true");
}

test "browser tabs: a page can open only so many" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    r.activated();
    for (0..30) |_| {
        r.activated();
        _ = try r.evalIn(0, "globalThis.n=(globalThis.n??0)+(open('/b')?1:0);0");
        try r.settle();
        try r.browser.activate(0);
    }
    try r.expectIn(0, "String(n)", "20");
}

test "browser tabs: the address bar never names a page that has not arrived" {
    const r = try Rig.init(900, 600);
    defer r.deinit();
    try r.openPath("/a");
    r.activated();
    _ = try r.eval("w=open('');w.document.body.textContent='not the bank';w.location='/hang'");
    for (0..20) |_| try r.step();
    const t = r.browser.current().?;
    try std.testing.expect(t.isLoading() and t.core.next != null);
    try std.testing.expectEqualStrings("about:blank", t.address.text.items);
    try r.browser.activate(0);
    _ = try r.eval("location='/hang'");
    for (0..20) |_| try r.step();
    try std.testing.expect(r.browser.current().?.core.next != null);
    try std.testing.expect(std.mem.endsWith(u8, r.browser.current().?.address.text.items, "/a"));
}
