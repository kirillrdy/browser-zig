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
const site_data = @import("site_data.zig");
const links = @import("window_links.zig");
const Message = @import("threads/Message.zig");
const tabs = @import("tabs.zig");
const webgl = @import("webgl.zig");
const workers = @import("workers.zig");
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
        .devicePixelRatio => .number(tabs.pixelRatio(page)),
        .length => .int(@intCast(page.children.items.len)),
    };
}

const Relation = enum(u32) { window, self, frames, parent, top, frameElement, document };

fn relation(vm: *Vm, c: *const Call) Error!Value {
    const viewer = b.pageOf(vm);
    var page = thisPage(vm, c);
    switch (@as(Relation, @fromBackingInt(c.native().magic))) {
        .window, .self, .frames => {},
        .parent => page = page.parent orelse page,
        .top => while (page.parent) |p| {
            page = p;
        },
        .frameElement => return if (page.parent != null and try links.mayTouch(viewer, page.parent.?)) b.wrapOptional(page.frame_element) else .null,
        .document => return b.wrap(page.document.root),
    }
    return links.windowOf(viewer, page);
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
    const wanted_mode = try b.string(vm, c.arg(6));
    const fetch_mode: net.Mode = if (std.mem.eql(u8, wanted_mode, "no-cors")) .no_cors else if (std.mem.eql(u8, wanted_mode, "same-origin")) .same_origin else if (std.mem.eql(u8, wanted_mode, "navigate")) .navigate else .cors;
    const destination: net.Destination = if (c.args.len > 7) std.meta.stringToEnum(net.Destination, try b.string(vm, c.arg(7))) orelse .empty else .empty;
    const cache = std.meta.stringToEnum(net.Cache.Mode, try workers.underscored(vm, c.arg(8))) orelse .default;
    try page.engine.request(page, .{ .cache = cache, .url = try target.format(a), .method = try b.string(vm, c.arg(0)), .headers = headers.items, .body = body, .credentials = credentials, .mode = fetch_mode, .destination = destination }, c.arg(4));
    return .undefined;
}

fn isForbidden(name: []const u8) bool {
    for ([_][]const u8{ "connection", "content-length", "cookie", "cookie2", "host", "origin", "referer", "te", "trailer", "transfer-encoding", "upgrade" }) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

fn registerBlob(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    return b.text(vm, try page.engine.registerBlob(js.typed_array.bytesOf(c.arg(0)) orelse "", try b.string(vm, c.arg(1)), page.ownUrl()));
}

fn revokeBlob(vm: *Vm, c: *const Call) Error!Value {
    b.engineOf(vm).threads.shared.revokeBlob(try b.string(vm, c.arg(0)));
    return .undefined;
}

fn encodeUtf8(vm: *Vm, c: *const Call) Error!Value {
    const string = try b.wellFormed(vm, c.arg(0));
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

fn newBytes(vm: *Vm, bytes: []const u8) Error!Value {
    const array = try js.typed_array.newArray(vm, .uint8, @intCast(bytes.len));
    if (bytes.len > 0) @memcpy(js.typed_array.bytesOf(.object(array)).?[0..bytes.len], bytes);
    return .object(array);
}

const hashes = .{
    .{ "SHA-1", std.crypto.hash.Sha1 },
    .{ "SHA-256", std.crypto.hash.sha2.Sha256 },
    .{ "SHA-384", std.crypto.hash.sha2.Sha384 },
    .{ "SHA-512", std.crypto.hash.sha2.Sha512 },
};

fn digest(vm: *Vm, c: *const Call) Error!Value {
    const name = try b.string(vm, c.arg(0));
    const data = js.typed_array.bytesOf(c.arg(1)) orelse "";
    inline for (hashes) |h| if (std.mem.eql(u8, name, h[0])) {
        var out: [h[1].digest_length]u8 = undefined;
        h[1].hash(data, &out, .{});
        return newBytes(vm, &out);
    };
    return .null;
}

fn hmac(vm: *Vm, c: *const Call) Error!Value {
    const name = try b.string(vm, c.arg(0));
    const key = js.typed_array.bytesOf(c.arg(1)) orelse "";
    const data = js.typed_array.bytesOf(c.arg(2)) orelse "";
    inline for (hashes) |h| if (std.mem.eql(u8, name, h[0])) {
        const Hmac = std.crypto.auth.hmac.Hmac(h[1]);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return newBytes(vm, &out);
    };
    return .null;
}

fn aesGcm(vm: *Vm, c: *const Call) Error!Value {
    const encrypts = c.arg(0).truthy();
    const key = js.typed_array.bytesOf(c.arg(1)) orelse return .null;
    const iv = js.typed_array.bytesOf(c.arg(2)) orelse return .null;
    const extra = js.typed_array.bytesOf(c.arg(3)) orelse "";
    const data = js.typed_array.bytesOf(c.arg(4)) orelse "";
    if (iv.len != 12) return .null;
    inline for (.{ std.crypto.aead.aes_gcm.Aes128Gcm, std.crypto.aead.aes_gcm.Aes256Gcm }) |Gcm| if (key.len == Gcm.key_length) {
        const tag_length = Gcm.tag_length;
        if (encrypts) {
            const out = try b.scratch(vm).alloc(u8, data.len + tag_length);
            Gcm.encrypt(out[0..data.len], out[data.len..][0..tag_length], data, extra, iv[0..12].*, key[0..Gcm.key_length].*);
            return newBytes(vm, out);
        }
        if (data.len < tag_length) return .null;
        const length = data.len - tag_length;
        const out = try b.scratch(vm).alloc(u8, length);
        Gcm.decrypt(out, data[0..length], data[length..][0..tag_length].*, extra, iv[0..12].*, key[0..Gcm.key_length].*) catch return .null;
        return newBytes(vm, out);
    };
    return .null;
}

const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

fn ecSign(vm: *Vm, c: *const Call) Error!Value {
    const key = js.typed_array.bytesOf(c.arg(0)) orelse return .null;
    const data = js.typed_array.bytesOf(c.arg(1)) orelse "";
    if (key.len != 32) return .null;
    const secret = Ecdsa.SecretKey.fromBytes(key[0..32].*) catch return .null;
    const pair = Ecdsa.KeyPair.fromSecretKey(secret) catch return .null;
    var noise: [Ecdsa.noise_length]u8 = undefined;
    b.engineOf(vm).io.random(&noise);
    const signature = pair.sign(data, noise) catch return .null;
    return newBytes(vm, &signature.toBytes());
}

fn ecVerify(_: *Vm, c: *const Call) Error!Value {
    const key = js.typed_array.bytesOf(c.arg(0)) orelse return .false;
    const signature = js.typed_array.bytesOf(c.arg(1)) orelse return .false;
    const data = js.typed_array.bytesOf(c.arg(2)) orelse "";
    if (signature.len != 64) return .false;
    const public = Ecdsa.PublicKey.fromSec1(key) catch return .false;
    Ecdsa.Signature.fromBytes(signature[0..64].*).verify(data, public) catch return .false;
    return .boolean(true);
}

fn ecPublic(vm: *Vm, c: *const Call) Error!Value {
    const key = js.typed_array.bytesOf(c.arg(0)) orelse return .null;
    if (key.len == 32) {
        const secret = Ecdsa.SecretKey.fromBytes(key[0..32].*) catch return .null;
        const pair = Ecdsa.KeyPair.fromSecretKey(secret) catch return .null;
        return newBytes(vm, &pair.public_key.toUncompressedSec1());
    }
    const public = Ecdsa.PublicKey.fromSec1(key) catch return .null;
    return newBytes(vm, &public.toUncompressedSec1());
}

fn ecShared(vm: *Vm, c: *const Call) Error!Value {
    const key = js.typed_array.bytesOf(c.arg(0)) orelse return .null;
    const other = js.typed_array.bytesOf(c.arg(1)) orelse return .null;
    if (key.len != 32) return .null;
    const public = Ecdsa.PublicKey.fromSec1(other) catch return .null;
    const point = public.p.mul(key[0..32].*, .big) catch return .null;
    return newBytes(vm, &point.affineCoordinates().x.toBytes(.big));
}

fn processors(_: *Vm, _: *const Call) Error!Value {
    return .int(@intCast(std.Thread.getCpuCount() catch 1));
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
    return post(vm, thisPage(vm, c), c);
}

pub fn post(vm: *Vm, page: *Page, c: *const Call) Error!Value {
    const sender: *Page = if (vm.depth > 0) @ptrCast(@alignCast(vm.frames[vm.depth - 1].closure.realm.host.?)) else b.pageOf(vm);
    const wanted = if (c.arg(1).isObject()) try b.member(vm, c.arg(1), "targetOrigin") else c.arg(1);
    const is_wanted = try mayReceive(vm, sender, page, if (wanted == .undefined) "/" else try b.string(vm, wanted));
    const transfer = if (c.args.len > 2) c.arg(2) else if (c.arg(1).isObject()) try b.member(vm, c.arg(1), "transfer") else .undefined;
    if (!try links.mayTouch(sender, page)) return postAcross(vm, sender, page, c.arg(0), transfer, is_wanted);
    const data = try vm.call(try vm.getNamed(page.prelude, "clone"), .undefined, &.{c.arg(0)});
    if (is_wanted) try deliver(vm, sender, page, data, transfer);
    return .undefined;
}

fn postAcross(vm: *Vm, sender: *Page, page: *Page, data: Value, transfer: Value, is_wanted: bool) Error!Value {
    const saved = vm.realm;
    defer vm.realm = saved;
    vm.realm = sender.realm;
    const lists = try vm.call(try vm.getNamed(sender.prelude, "transfers"), .undefined, &.{transfer});
    var message = try Message.pack(vm, data, try vm.get(lists, .int(0)), try vm.get(lists, .int(1)));
    defer message.deinit(page.engine.threads.shared.gpa);
    if (!is_wanted or page.detached) return .undefined;
    vm.realm = page.realm;
    const arrived = message.unpack(vm) catch |err| return if (err == error.JsException) .undefined else err;
    const parts = arrived orelse return .undefined;
    try deliver(vm, sender, page, try vm.get(parts, .int(0)), try vm.get(parts, .int(1)));
    return .undefined;
}

fn deliver(vm: *Vm, sender: *Page, page: *Page, data: Value, ports: Value) Error!void {
    const origin = if (try url_parser.parse(b.scratch(vm), sender.ownUrl(), null)) |u| try u.origin(b.scratch(vm)) else "null";
    const packet = try vm.newArray(&.{ data, try b.text(vm, origin), try links.windowOf(page, sender), ports });
    try page.engine.queueCallback(page, try vm.getNamed(page.prelude, "receive"), .object(packet));
}

fn mayReceive(vm: *Vm, sender: *Page, page: *Page, wanted: []const u8) Error!bool {
    if (std.mem.eql(u8, wanted, "*")) return true;
    if (std.mem.eql(u8, wanted, "/")) return links.mayTouch(sender, page);
    const a = b.scratch(vm);
    const u = try url_parser.parse(a, wanted, null) orelse return b.throwDom(vm, "SyntaxError", "Failed to execute 'postMessage' on 'Window': Invalid target origin '{s}' in a call to 'postMessage'.", .{wanted});
    const origin = try u.origin(a);
    return !std.mem.eql(u8, origin, "null") and std.mem.eql(u8, origin, try site_data.originOf(a, page.ownUrl()));
}

fn isLive(_: *Vm, c: *const Call) Error!Value {
    const page: *Page = @ptrCast(@alignCast(b.hostPointer(c.arg(0), &b.window_class) orelse return .false));
    return .boolean(!page.detached);
}

fn getStorage(vm: *Vm, c: *const Call) Error!Value {
    const map = try storageOf(vm, c);
    if (map.asObject().shape.prototype == null) try map.asObject().setPrototypeRaw(&vm.heap, vm.realm.get(.map_prototype));
    return map;
}

fn storageOf(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const origin = try site_data.originOf(b.scratch(vm), page.ownUrl());
    const owner = if (std.mem.eql(u8, origin, "null")) try std.fmt.allocPrint(b.scratch(vm), "null#{d}", .{links.creatorOf(page).id}) else origin;
    if (c.native().magic == 1) if (try tabs.sessionOf(page, owner)) |map| return map;
    const key = try std.fmt.allocPrint(b.scratch(vm), "{s}{s}", .{ switch (c.native().magic) {
        0 => "local:",
        1 => "session:",
        2 => "databases:",
        3 => "registrations:",
        else => "caches:",
    }, owner });
    const is_new = !page.engine.storages.contains(key);
    const map = try page.engine.storage(vm, key);
    if (is_new and c.native().magic == 0) try site_data.fillLocal(vm, origin, map.asObject());
    return map;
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

pub const NativeEntry = struct { []const u8, js.Vm.NativeOptions, @import("../js/function.zig").NativeFn };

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
        .{ "stop", .{}, helpers.returnUndefined },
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
        try vm.defineAccessor(w, key, try vm.newNative(key, relation, .{ .magic = @backingInt(n) }), setter, .{ .configurable = setter != null or page.is_worker, .enumerable = true });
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
        .{ "digest", .{}, digest },
        .{ "hmac", .{}, hmac },
        .{ "aesGcm", .{}, aesGcm },
        .{ "ecSign", .{}, ecSign },
        .{ "ecVerify", .{}, ecVerify },
        .{ "ecPublic", .{}, ecPublic },
        .{ "ecShared", .{}, ecShared },
        .{ "processors", .{}, processors },
        .{ "ecGenerateP256", .{}, ecGenerateP256 },
        .{ "parseDocument", .{}, nodes.parseDocument },
        .{ "serialize", .{}, serialize },
        .{ "watchGeometry", .{}, watchGeometry },
        .{ "needGeometry", .{}, setNeedsFrame },
        .{ "localStorage", .{ .magic = 0 }, getStorage },
        .{ "sessionStorage", .{ .magic = 1 }, getStorage },
        .{ "databases", .{ .magic = 2 }, getStorage },
        .{ "registrations", .{ .magic = 3 }, getStorage },
        .{ "cacheStorage", .{ .magic = 4 }, getStorage },
        .{ "isLive", .{}, isLive },
        .{ "glCheck", .{}, webgl.check },
        .{ "glLink", .{}, webgl.link },
        .{ "glDraw", .{}, webgl.draw },
        .{ "glClear", .{}, webgl.clear },
        .{ "glUnpack", .{}, webgl.unpack },
        .{ "glRestrict", .{}, webgl.restrict },
        .{ "glShrink", .{}, webgl.shrink },
        .{ "glBlit", .{}, webgl.blit },
        .{ "glHalve", .{}, webgl.halve },
        .{ "glPicture", .{}, webgl.picture },
        .{ "glPresent", .{}, webgl.present },
        .{ "glFrame", .{}, webgl.frame },
        .{ "submitForm", .{}, @import("submission.zig").entries },
        .{ "media", .{}, @import("media.zig").create },
    });
    try installAll(vm, o, &workers.functions);
    try installAll(vm, o, &@import("threads/threads.zig").functions);
    try installAll(vm, o, &@import("sockets.zig").functions);
    try installAll(vm, o, &site_data.functions);
    try installAll(vm, o, &@import("fonts.zig").functions);
    try installAll(vm, o, &@import("text_decoder.zig").functions);
    try installAll(vm, o, &@import("caret.zig").functions);
    try installAll(vm, o, &@import("internals.zig").functions);
    try installAll(vm, o, &@import("validation.zig").functions);
    return o;
}

fn serialize(vm: *Vm, c: *const Call) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    try @import("serializer.zig").node(b.scratch(vm), &out, try b.argNode(vm, c, 0), true);
    return b.text(vm, out.items);
}
