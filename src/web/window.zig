const std = @import("std");
const base64 = @import("../base64.zig");
const media = @import("../css/media.zig");
const net = @import("../net.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const declarations = @import("declarations.zig");
const editing = @import("editing.zig");
const elements = @import("elements.zig");
const events = @import("events.zig");
const nodes = @import("nodes.zig");
const range = @import("range.zig");
const url_parser = @import("url.zig");
const parser = @import("../css/parser.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const helpers = js.helpers;

pub fn constructRect(vm: *Vm, c: *const Call) Error!Value {
    var v: [4]f32 = undefined;
    for (&v, 0..) |*x, i| x.* = if (i < c.args.len) try b.float(vm, c.args[i]) else 0;
    return elements.rectObject(vm, b.pageOf(vm), v[0], v[1], v[2], v[3]);
}

fn thisPage(vm: *Vm, c: *const Call) *Page {
    if (b.hostPointer(c.this, &b.window_class)) |p| return @ptrCast(@alignCast(p));
    return b.pageOf(vm);
}

const TimerKind = enum(u32) { setTimeout, setInterval, setImmediate };

fn setTimer(vm: *Vm, c: *const Call) Error!Value {
    const page = thisPage(vm, c);
    const kind: TimerKind = @fromBackingInt(c.native().magic);
    var callback = c.arg(0);
    if (!Vm.isCallable(callback)) callback = try vm.createFunction("", try b.string(vm, callback), false, false);
    const delay = if (kind == .setImmediate or c.args.len < 2) 0 else try vm.toNumber(c.arg(1));
    const extra: usize = if (kind == .setImmediate) 1 else 2;
    const args: Value = if (c.args.len > extra) .object(try vm.newArray(c.args[extra..])) else .undefined;
    return .int(try page.engine.addTimer(page, callback, args, if (std.math.isFinite(delay)) @max(0, delay) else 0, kind == .setInterval));
}

fn clearTimer(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isNullish()) return .undefined;
    b.engineOf(vm).removeTimer(try vm.toInt32(c.arg(0)));
    return .undefined;
}

fn requestAnimationFrame(vm: *Vm, c: *const Call) Error!Value {
    const page = thisPage(vm, c);
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("parameter 1 is not of type 'Function'.", .{});
    page.frame_id += 1;
    try page.frame_callbacks.append(page.gpa, .{ .id = page.frame_id, .callback = c.arg(0) });
    return .int(page.frame_id);
}

fn cancelAnimationFrame(vm: *Vm, c: *const Call) Error!Value {
    const page = thisPage(vm, c);
    const id = try vm.toInt32(c.arg(0));
    for (page.frame_callbacks.items) |*f| if (f.id == id) {
        f.callback = .undefined;
    };
    return .undefined;
}

fn queueMicrotask(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("parameter 1 is not of type 'Function'.", .{});
    try js.promise.enqueue(vm, .{ .callback = .{ .function = c.arg(0) } });
    return .undefined;
}

fn getSelection(vm: *Vm, c: *const Call) Error!Value {
    const page = if (b.nodeFrom(c.this)) |n| b.pageOfNode(n) else thisPage(vm, c);
    return range.selectionOf(vm, page);
}

fn execCommand(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOfNode(try b.thisNode(vm, c));
    return .boolean(try editing.command(page, try b.string(vm, c.arg(0)), if (c.args.len > 2) try b.string(vm, c.arg(2)) else ""));
}

fn scroll(vm: *Vm, c: *const Call) Error!Value {
    const page = thisPage(vm, c);
    var to = try elements.scrollArguments(vm, c);
    if (c.native().magic == 1) for (&to, page.scroll) |*v, from| if (v.*) |*x| {
        x.* += from;
    };
    try page.scrollTo(to[0], to[1]);
    return .undefined;
}

fn encodeBase64(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    const text = try s.toUtf8(&vm.heap, b.scratch(vm));
    const a = b.scratch(vm);
    const bytes = try a.alloc(u8, text.len);
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| : (n += 1) {
        if (cp > 255) return b.throwDom(vm, "InvalidCharacterError", "The string to be encoded contains characters outside of the Latin1 range.", .{});
        bytes[n] = @intCast(cp);
    }
    const encoder = std.base64.standard.Encoder;
    return b.text(vm, encoder.encode(try a.alloc(u8, encoder.calcSize(n)), bytes[0..n]));
}

fn decodeBase64(vm: *Vm, c: *const Call) Error!Value {
    const a = b.scratch(vm);
    const text = try b.string(vm, c.arg(0));
    const bytes = base64.decode(a, text) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidBase64 => return b.throwDom(vm, "InvalidCharacterError", "The string to be decoded is not correctly encoded.", .{}),
    };
    var out: std.ArrayList(u8) = try .initCapacity(a, bytes.len * 2);
    for (bytes) |x| {
        var buffer: [2]u8 = undefined;
        out.appendSliceAssumeCapacity(buffer[0 .. std.unicode.utf8Encode(x, &buffer) catch unreachable]);
    }
    return b.text(vm, out.items);
}

const Number = enum(u32) { innerWidth, innerHeight, outerWidth, outerHeight, scrollX, scrollY, pageXOffset, pageYOffset, screenX, screenY, screenLeft, screenTop, devicePixelRatio, length };

fn number(vm: *Vm, c: *const Call) Error!Value {
    const page = thisPage(vm, c);
    return switch (@as(Number, @fromBackingInt(c.native().magic))) {
        .innerWidth, .outerWidth => .number(page.viewport.width),
        .innerHeight, .outerHeight => .number(page.viewport.height),
        .scrollX, .pageXOffset => .number(page.scroll[0]),
        .scrollY, .pageYOffset => .number(page.scroll[1]),
        .screenX, .screenY, .screenLeft, .screenTop => .int(0),
        .devicePixelRatio => .number(page.engine.pixel_ratio),
        .length => .int(@intCast(page.children.items.len)),
    };
}

const Relation = enum(u32) { window, self, frames, parent, top, opener, frameElement, document };

fn relation(vm: *Vm, c: *const Call) Error!Value {
    var page = thisPage(vm, c);
    switch (@as(Relation, @fromBackingInt(c.native().magic))) {
        .window, .self, .frames => {},
        .parent => page = page.parent orelse page,
        .top => while (page.parent) |p| {
            page = p;
        },
        .opener => return .null,
        .frameElement => return b.wrapOptional(page.frame_element),
        .document => return b.wrap(page.document.root),
    }
    return .object(page.window.?);
}

fn setNumber(vm: *Vm, c: *const Call) Error!Value {
    const key = c.native().captures[0];
    if (!c.this.isObject()) return .undefined;
    _ = try vm.defineOwn(c.this.asObject(), key, .data(c.arg(0), .data));
    return .undefined;
}

fn performanceNow(vm: *Vm, _: *const Call) Error!Value {
    return .number(b.pageOf(vm).now());
}

fn log(vm: *Vm, c: *const Call) Error!Value {
    const engine = b.engineOf(vm);
    var out: std.ArrayList(u8) = .empty;
    const a = b.scratch(vm);
    for (c.args, 0..) |v, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, try engine.describe(v, 0));
    }
    engine.print(if (c.native().magic == 1) "error" else "console", out.items);
    return .undefined;
}

fn dialog(vm: *Vm, c: *const Call) Error!Value {
    const engine = b.engineOf(vm);
    if (c.args.len > 0) engine.print("dialog", try b.string(vm, c.arg(0)));
    return switch (c.native().magic) {
        1 => .true,
        2 => .null,
        else => .undefined,
    };
}

fn getUrl(vm: *Vm, _: *const Call) Error!Value {
    return b.text(vm, b.pageOf(vm).url);
}

fn getBaseUrl(vm: *Vm, _: *const Call) Error!Value {
    return b.text(vm, b.pageOf(vm).base_url);
}

fn parseUrl(vm: *Vm, c: *const Call) Error!Value {
    const a = b.scratch(vm);
    const base = if (c.arg(1).isNullish()) null else try b.string(vm, c.arg(1));
    const u = (try url_parser.parse(a, try b.string(vm, c.arg(0)), base)) orelse return .null;
    const list = try vm.newArray(&.{});
    for ([_][]const u8{ u.scheme, u.username, u.password, u.host, u.port, u.path, u.query, u.fragment, try u.origin(a), try u.format(a) }) |part| {
        try list.push(&vm.heap, try b.text(vm, part));
    }
    return .object(list);
}

fn navigate(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const text = try b.string(vm, c.arg(0));
    try page.navigate(text, c.arg(1).truthy());
    return .undefined;
}

fn reload(vm: *Vm, c: *const Call) Error!Value {
    const page = if (c.args.len > 0) try pageOfHistory(vm, c.arg(0)) else b.pageOf(vm);
    try page.reload();
    return .undefined;
}

/// The page that a history object is of, which need not be the one the calling function is of.
fn pageOfHistory(vm: *Vm, history: Value) Error!*Page {
    const current = b.pageOf(vm);
    if (try hasHistory(vm, current, history)) return current;
    var top = current;
    while (top.parent) |parent| top = parent;
    return try findHistory(vm, top, history) orelse vm.throwType("Illegal invocation", .{});
}

fn findHistory(vm: *Vm, page: *Page, history: Value) Error!?*Page {
    if (try hasHistory(vm, page, history)) return page;
    for (page.children.items) |child| if (try findHistory(vm, child, history)) |found| return found;
    return null;
}

fn hasHistory(vm: *Vm, page: *Page, history: Value) Error!bool {
    if (!history.isObject() or !page.prelude.isObject()) return false;
    const own = try vm.getNamed(page.prelude, "history");
    return own.isObject() and own.asObject() == history.asObject();
}

fn historyPush(vm: *Vm, c: *const Call) Error!Value {
    const page = try pageOfHistory(vm, c.arg(0));
    var target: []const u8 = page.url;
    if (!c.arg(2).isNullish()) {
        const u = (try url_parser.parse(b.scratch(vm), try b.string(vm, c.arg(2)), page.base_url)) orelse return b.throwDom(vm, "SecurityError", "A history state object with this URL cannot be created.", .{});
        target = try u.format(b.scratch(vm));
        const old = (try url_parser.parse(b.scratch(vm), page.url, null)) orelse u;
        if (!std.mem.eql(u8, u.scheme, old.scheme) or !std.mem.eql(u8, u.host, old.host) or !std.mem.eql(u8, u.port, old.port)) {
            return b.throwDom(vm, "SecurityError", "A history state object with URL '{s}' cannot be created in a document with origin '{s}'.", .{ target, try old.origin(b.scratch(vm)) });
        }
    }
    try page.pushEntry(try page.keep(target), c.arg(1), c.arg(3).truthy());
    return .undefined;
}

fn historyState(vm: *Vm, c: *const Call) Error!Value {
    const page = try pageOfHistory(vm, c.arg(0));
    return page.entries.items[page.entry].state;
}

fn historyLength(vm: *Vm, c: *const Call) Error!Value {
    return .int(@intCast((try pageOfHistory(vm, c.arg(0))).entries.items.len));
}

fn historyGo(vm: *Vm, c: *const Call) Error!Value {
    try (try pageOfHistory(vm, c.arg(0))).traverse(try vm.toInt32(c.arg(1)));
    return .undefined;
}

fn matchMedia(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(media.matches(try b.string(vm, c.arg(0)), b.pageOf(vm).viewport));
}

fn supports(vm: *Vm, c: *const Call) Error!Value {
    if (c.args.len < 2) return .boolean(parser.supports(try std.fmt.allocPrint(b.scratch(vm), "({s})", .{try b.string(vm, c.arg(0))})));
    return .boolean(parser.supportsDeclaration(try b.string(vm, c.arg(0)), try b.string(vm, c.arg(1))));
}

fn queueTask(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    try page.engine.queueCallback(page, c.arg(0), if (c.args.len > 1) c.arg(1) else .empty);
    return .undefined;
}

fn request(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const a = b.scratch(vm);
    const target = (try url_parser.parse(a, try b.string(vm, c.arg(1)), page.base_url)) orelse return vm.throwType("Failed to parse URL from {s}", .{try b.string(vm, c.arg(1))});
    var headers: std.ArrayList(std.http.Header) = .empty;
    if (c.arg(2).isObject()) {
        const n = try vm.lengthOf(c.arg(2).asObject());
        var i: i32 = 0;
        while (i + 1 < n) : (i += 2) {
            const name = try b.string(vm, try vm.get(c.arg(2), .int(i)));
            const value = try b.string(vm, try vm.get(c.arg(2), .int(i + 1)));
            if (std.mem.findAny(u8, name, "\r\n:") != null or std.mem.findAny(u8, value, "\r\n") != null or isForbidden(name)) continue;
            try headers.append(a, .{ .name = name, .value = value });
        }
    }
    const body: ?[]const u8 = if (c.arg(3).isNullish()) null else js.typed_array.bytesOf(c.arg(3)) orelse try b.string(vm, c.arg(3));
    const mode = try b.string(vm, c.arg(5));
    const credentials = std.meta.stringToEnum(net.Credentials, mode) orelse .same_origin;
    try page.engine.request(page, .{ .url = try target.format(a), .method = try b.string(vm, c.arg(0)), .headers = headers.items, .body = body, .credentials = credentials }, c.arg(4));
    return .undefined;
}

/// Whether only the browser may set a header.
fn isForbidden(name: []const u8) bool {
    for ([_][]const u8{ "connection", "content-length", "cookie", "cookie2", "host", "origin", "referer", "te", "trailer", "transfer-encoding", "upgrade" }) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

fn registerBlob(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    return b.text(vm, try page.engine.registerBlob(js.typed_array.bytesOf(c.arg(0)) orelse "", try b.string(vm, c.arg(1)), page.url));
}

fn revokeBlob(vm: *Vm, c: *const Call) Error!Value {
    b.engineOf(vm).revokeBlob(try b.string(vm, c.arg(0)));
    return .undefined;
}

fn encodeUtf8(vm: *Vm, c: *const Call) Error!Value {
    const string = try b.string(vm, c.arg(0));
    const array = try js.typed_array.newArray(vm, .uint8, string.len);
    @memcpy(js.typed_array.bytesOf(.object(array)).?[0..string.len], string);
    return .object(array);
}

fn decodeUtf8(vm: *Vm, c: *const Call) Error!Value {
    const bytes = js.typed_array.bytesOf(c.arg(0)) orelse return vm.name(.empty);
    return b.text(vm, std.mem.cutPrefix(u8, bytes, "\xEF\xBB\xBF") orelse bytes);
}

fn randomBytes(vm: *Vm, c: *const Call) Error!Value {
    const bytes = js.typed_array.bytesOf(c.arg(0)) orelse return vm.throwType("parameter 1 is not of type 'ArrayBufferView'.", .{});
    b.engineOf(vm).io.random(bytes);
    return c.arg(0);
}

fn sha256Digest(vm: *Vm, c: *const Call) Error!Value {
    const bytes = js.typed_array.bytesOf(c.arg(0)) orelse "";
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    const array = try js.typed_array.newArray(vm, .uint8, 32);
    @memcpy(js.typed_array.bytesOf(.object(array)).?[0..32], &out);
    return .object(array);
}

fn ecGenerateP256(vm: *Vm, _: *const Call) Error!Value {
    const P256 = std.crypto.ecc.P256;
    var priv: [32]u8 = undefined;
    b.engineOf(vm).io.random(&priv);
    const pub_pt = P256.basePoint.mul(priv, .big) catch return vm.throwType("Key generation failed", .{});
    const uncomp = pub_pt.toUncompressedSec1();
    const array = try js.typed_array.newArray(vm, .uint8, 32 + 65);
    const dst = js.typed_array.bytesOf(.object(array)).?;
    @memcpy(dst[0..32], &priv);
    @memcpy(dst[32..97], &uncomp);
    return .object(array);
}

fn watchGeometry(vm: *Vm, c: *const Call) Error!Value {
    b.pageOf(vm).geometry_observer = c.arg(0);
    return .undefined;
}

fn setNeedsFrame(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    page.has_geometry_observers = c.arg(0).truthy();
    page.needs_paint = true;
    return .undefined;
}

fn postTarget(vm: *Vm, c: *const Call) Error!Value {
    const page = thisPage(vm, c);
    const sender: *Page = if (vm.depth > 0) @ptrCast(@alignCast(vm.frames[vm.depth - 1].closure.realm.host.?)) else b.pageOf(vm);
    const receive = try vm.getNamed(page.prelude, "receive");
    const clone = try vm.getNamed(page.prelude, "clone");
    const data = try vm.call(clone, .undefined, &.{c.arg(0)});
    const origin = if (try url_parser.parse(b.scratch(vm), sender.url, null)) |u| try u.origin(b.scratch(vm)) else "null";
    const packet = try vm.newArray(&.{ data, try b.text(vm, origin), .object(sender.window.?), if (c.args.len > 2) c.arg(2) else if (c.arg(1).isObject()) try b.member(vm, c.arg(1), "transfer") else .undefined });
    try page.engine.queueCallback(page, receive, .object(packet));
    return .undefined;
}

fn getStorage(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const key = try std.fmt.allocPrint(b.scratch(vm), "{s}{s}", .{ if (c.native().magic == 0) "local:" else "session:", if (try url_parser.parse(b.scratch(vm), page.url, null)) |u| (if (std.mem.eql(u8, u.scheme, "file:")) "file:" else try u.origin(b.scratch(vm))) else "null" });
    return page.engine.storage(vm, key);
}

const named_class: js.object.HostClass = .{ .name = "WindowProperties", .get = namedElement };

pub fn namedElements(vm: *Vm, page: *Page, parent: ?*Object) Error!*Object {
    const o = try vm.newObjectWith(parent, .host);
    o.data = .{ .host = .{ .class = &named_class, .ptr = page } };
    return o;
}

fn namedElement(vm: *Vm, o: *Object, key: Value) Error!?Value {
    if (!key.isString()) return null;
    const page: *Page = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (!page.document.has_view) return null;
    const node = nodes.elementById(page.document, try b.string(vm, key)) orelse return null;
    return try b.wrap(node);
}

const NativeEntry = struct { []const u8, js.Vm.NativeOptions, @import("../js/function.zig").NativeFn };

fn installAll(vm: *Vm, o: *Object, list: []const NativeEntry) Error!void {
    for (list) |e| {
        const key = try vm.keyFrom(e[0]);
        try vm.define(o, key, .object(try vm.newNative(key, e[2], e[1])), .{ .writable = true, .configurable = true, .enumerable = true });
    }
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    const w = page.realm.global;
    try installAll(vm, w, &.{
        .{ "setTimeout", .{ .length = 1, .magic = 0 }, setTimer },
        .{ "setInterval", .{ .length = 1, .magic = 1 }, setTimer },
        .{ "clearTimeout", .{ .length = 1 }, clearTimer },
        .{ "clearInterval", .{ .length = 1 }, clearTimer },
        .{ "requestAnimationFrame", .{ .length = 1 }, requestAnimationFrame },
        .{ "cancelAnimationFrame", .{ .length = 1 }, cancelAnimationFrame },
        .{ "queueMicrotask", .{ .length = 1 }, queueMicrotask },
        .{ "getComputedStyle", .{ .length = 1 }, declarations.getComputedStyle },
        .{ "getSelection", .{}, getSelection },
        .{ "scroll", .{}, scroll },
        .{ "scrollTo", .{}, scroll },
        .{ "scrollBy", .{ .magic = 1 }, scroll },
        .{ "btoa", .{ .length = 1 }, encodeBase64 },
        .{ "atob", .{ .length = 1 }, decodeBase64 },
        .{ "alert", .{}, dialog },
        .{ "confirm", .{ .magic = 1 }, dialog },
        .{ "prompt", .{ .magic = 2 }, dialog },
        .{ "print", .{}, helpers.returnUndefined },
        .{ "focus", .{}, helpers.returnUndefined },
        .{ "blur", .{}, helpers.returnUndefined },
        .{ "close", .{}, helpers.returnUndefined },
        .{ "stop", .{}, helpers.returnUndefined },
        .{ "open", .{ .magic = 2 }, dialog },
        .{ "postMessage", .{ .length = 1 }, postTarget },
    });
    for (std.enums.values(Number)) |n| {
        const key = try vm.keyFrom(@tagName(n));
        const getter = try vm.newNative(key, number, .{ .magic = @backingInt(n) });
        const setter = try vm.newNative(key, setNumber, .{ .captures = .{ key, .undefined, .undefined } });
        try vm.defineAccessor(w, key, getter, setter, .{ .configurable = true, .enumerable = true });
    }
    for (std.enums.values(Relation)) |n| {
        const key = try vm.keyFrom(@tagName(n));
        const setter = switch (n) {
            .window, .document, .top => null,
            else => try vm.newNative(key, setNumber, .{ .captures = .{ key, .undefined, .undefined } }),
        };
        try vm.defineAccessor(w, key, try vm.newNative(key, relation, .{ .magic = @backingInt(n) }), setter, .{ .configurable = setter != null, .enumerable = true });
    }
    try events.installHandlers(vm, w, .window);
    try nodes.method(vm, page, .Document, "getSelection", getSelection, 0, 0);
    try nodes.method(vm, page, .Document, "execCommand", execCommand, 1, 0);

    const console = try vm.newObject();
    for ([_][]const u8{ "log", "info", "debug", "warn", "dir", "error", "trace" }) |name| try installAll(vm, console, &.{.{ name, .{ .magic = @intFromBool(std.mem.eql(u8, name, "error")) }, log }});
    for ([_][]const u8{ "assert", "group", "groupCollapsed", "groupEnd", "table", "time", "timeEnd", "timeLog", "count", "countReset", "clear", "timeStamp", "profile", "profileEnd" }) |name| try installAll(vm, console, &.{.{ name, .{}, helpers.returnUndefined }});
    try vm.define(w, try vm.keyFrom("console"), .object(console), .method);
}

pub fn hostObject(vm: *Vm) Error!*Object {
    const o = try vm.newObject();
    try installAll(vm, o, &.{
        .{ "now", .{}, performanceNow },
        .{ "url", .{}, getUrl },
        .{ "baseUrl", .{}, getBaseUrl },
        .{ "parseUrl", .{}, parseUrl },
        .{ "navigate", .{}, navigate },
        .{ "reload", .{}, reload },
        .{ "historyPush", .{}, historyPush },
        .{ "historyState", .{}, historyState },
        .{ "historyLength", .{}, historyLength },
        .{ "historyGo", .{}, historyGo },
        .{ "matchMedia", .{}, matchMedia },
        .{ "supports", .{}, supports },
        .{ "task", .{}, queueTask },
        .{ "request", .{}, request },
        .{ "registerBlob", .{}, registerBlob },
        .{ "revokeBlob", .{}, revokeBlob },
        .{ "encode", .{}, encodeUtf8 },
        .{ "decode", .{}, decodeUtf8 },
        .{ "random", .{}, randomBytes },
        .{ "sha256", .{}, sha256Digest },
        .{ "ecGenerateP256", .{}, ecGenerateP256 },
        .{ "parseDocument", .{}, nodes.parseDocument },
        .{ "serialize", .{}, serialize },
        .{ "watchGeometry", .{}, watchGeometry },
        .{ "needGeometry", .{}, setNeedsFrame },
        .{ "localStorage", .{ .magic = 0 }, getStorage },
        .{ "sessionStorage", .{ .magic = 1 }, getStorage },
        .{ "submitForm", .{}, formEntries },
        .{ "media", .{}, @import("media.zig").create },
    });
    return o;
}

fn serialize(vm: *Vm, c: *const Call) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    try @import("serializer.zig").node(b.scratch(vm), &out, try b.argNode(vm, c, 0), true);
    return b.text(vm, out.items);
}

fn formEntries(vm: *Vm, c: *const Call) Error!Value {
    const forms = @import("forms.zig");
    const form = try b.argNode(vm, c, 0);
    const list = try vm.newArray(&.{});
    const top = form.topmost();
    var it: ?*b.Node = top;
    while (it) |n| : (it = n.following(top)) {
        const name = n.attr("name") orelse continue;
        switch (n.tag() orelse continue) {
            .input, .select, .textarea => {},
            else => continue,
        }
        if (forms.formOf(n) != form or forms.isDisabled(n)) continue;
        if (n.isTag(.input)) if (n.attr("type")) |t| {
            if ((std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio")) and !n.isChecked()) continue;
        };
        try list.push(&vm.heap, try b.text(vm, name));
        try list.push(&vm.heap, try b.text(vm, try forms.valueOf(b.scratch(vm), n)));
    }
    return .object(list);
}
