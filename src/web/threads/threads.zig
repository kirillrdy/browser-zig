const std = @import("std");
const Allocator = std.mem.Allocator;
const net = @import("../../net.zig");
const Page = @import("../../Page.zig");
const b = @import("../bind.zig");
const Engine = @import("../Engine.zig");
const site_data = @import("../site_data.zig");
const sockets = @import("../sockets.zig");
const workers = @import("../workers.zig");
const Ask = @import("Ask.zig");
const Mailbox = @import("Mailbox.zig");
const Message = @import("Message.zig");
const Shared = @import("Shared.zig");
const Thread = @import("Thread.zig");
const Mail = @import("mail.zig").Mail;
const ports = @import("ports.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;

pub const State = struct {
    shared: *Shared,
    mailbox: *Mailbox,
    own: ?*Thread = null,
    children: std.ArrayList(*Thread) = .empty,
    ports: ports.Table = .{},
    asks: std.AutoHashMapUnmanaged(u32, *Engine.Resource) = .empty,
    next_ask: u32 = 1,
};

const turn_ms = 8;

pub fn start(e: *Engine) Allocator.Error!void {
    const shared = try Shared.create(e);
    errdefer shared.destroy();
    e.threads = .{ .shared = shared, .mailbox = try Mailbox.create(shared.gpa, shared.io, e.wake, &shared.memory) };
}

pub fn join(e: *Engine, t: *Thread) void {
    e.threads = .{ .shared = t.shared, .mailbox = t.mailbox.retain(), .own = t };
}

pub fn stopAll(e: *Engine) void {
    const list = &e.threads.children;
    for (list.items) |t| t.stop();
    if (e.threads.own == null) waitForAll(e);
    for (list.items) |t| t.join();
    list.deinit(e.gpa);
    list.* = .empty;
}

fn waitForAll(e: *Engine) void {
    const end = e.now() + e.threads.shared.limits.patience_ms;
    for (e.threads.children.items) |t| while (!t.is_done.load(.acquire)) {
        if (e.now() > end) abandon(e);
        e.io.sleep(.fromMilliseconds(1), .awake) catch {};
    };
}

fn abandon(e: *Engine) noreturn {
    e.data.finish();
    std.log.err("a worker did not stop in time", .{});
    std.process.exit(if (@import("builtin").is_test) 1 else 0);
}

pub fn deinit(e: *Engine) void {
    const s = &e.threads;
    s.asks.deinit(e.gpa);
    ports.deinit(e);
    s.mailbox.close();
    if (s.own == null) {
        s.mailbox.release();
        return s.shared.destroy();
    }
    s.shared.forget(e);
    s.mailbox.release();
}

pub fn forget(e: *Engine, page: *const Page) void {
    ports.forget(e, page);
    e.threads.shared.unlisten(e.threads.mailbox, page.id, null);
    e.threads.shared.databases.forget(e.threads.mailbox, page.id);
}

pub fn endOf(e: *Engine, page: *const Page) void {
    for (e.threads.children.items) |t| if (t.owner == page.id) t.stop();
}

pub fn hasBusy(e: *const Engine) bool {
    if (!e.threads.mailbox.isEmpty()) return true;
    for (e.threads.children.items) |t| if (t.isWorking()) return true;
    return false;
}

fn childAt(e: *Engine, id: u32) ?*Thread {
    for (e.threads.children.items) |t| if (t.id == id) return t;
    return null;
}

fn pageAt(e: *Engine, id: u32) ?*Page {
    for (e.pages.items) |p| if (p.id == id) return if (p.detached) null else p;
    return null;
}

pub fn update(e: *Engine) Error!void {
    const m = e.threads.mailbox;
    const begin = e.now();
    while (e.now() - begin < turn_ms) {
        const letter = m.take() orelse break;
        defer m.drop(letter);
        try deliver(e, &letter.mail);
        if (e.threads.own) |t| if (t.page) |p| if (p.is_ending) return;
    }
}

fn hook(e: *Engine, page: *Page, name: []const u8, args: []const Value) Error!void {
    if (page.is_ending or !page.prelude.isObject()) return;
    e.nesting = 0;
    e.enter(page);
    _ = try e.callback(try e.vm.getNamed(page.prelude, name), .undefined, args);
}

fn ownerOf(e: *Engine, id: u32) ?*Page {
    const t = childAt(e, id) orelse return null;
    return if (t.is_stopping.load(.monotonic)) null else pageAt(e, t.owner);
}

fn deliver(e: *Engine, mail: *Mail) Error!void {
    const vm = e.vm;
    const shared = e.threads.shared;
    switch (mail.*) {
        .none => {},
        .from_page => |*x| {
            const page = e.threads.own.?.page.?;
            e.enter(page);
            try hook(e, page, "dedicatedMessage", &.{try x.unpack(vm) orelse return});
        },
        .from_worker => |*x| {
            const page = ownerOf(e, x.id) orelse return;
            e.enter(page);
            try hook(e, page, "fromWorker", &.{ .from(x.id), try x.message.unpack(vm) orelse return });
        },
        .failed => |x| {
            const page = ownerOf(e, x.id) orelse return;
            e.enter(page);
            const text: Value = if (x.text) |t| try b.text(vm, t) else .null;
            try hook(e, page, "workerFailed", &.{ .from(x.id), text, try b.text(vm, x.url) });
        },
        .ended => |id| try finish(e, id),
        .port => |id| if (ports.pageOf(e, id)) |page| try hook(e, page, "portReady", &.{.from(id)}),
        .broadcast => |*x| {
            const page = pageAt(e, shared.listenerIn(e.threads.mailbox, x.origin, x.name) orelse return) orelse return;
            e.enter(page);
            try hook(e, page, "broadcastArrived", &.{ try b.text(vm, x.name), try x.message.unpack(vm) orelse return });
        },
        .ask => |ask| {
            mail.* = .none;
            try Ask.serve(e, ask);
        },
        .answer => |ask| try Ask.receive(e, ask),
        .saved => |x| try e.data.settle(e, x.ticket, x.ok),
        .cleared => |x| try site_data.clearFor(e, x.origin, x.storage),
        .lock => |x| if (pageAt(e, x.page)) |page| try hook(e, page, "databaseLocked", &.{.from(x.id)}),
        .upgrade => |x| {
            const page = pageAt(e, x.page) orelse return shared.databases.told(x.area, e.threads.mailbox);
            e.enter(page);
            try hook(e, page, "databaseUpgrade", &.{ try b.text(vm, areaOf(x.area)), .number(x.old), if (x.new) |n| .number(n) else .null });
        },
        .freed => |x| if (pageAt(e, x.page)) |page| {
            e.enter(page);
            try hook(e, page, "databaseFreed", &.{try b.text(vm, areaOf(x.area))});
        },
    }
}

fn finish(e: *Engine, id: u32) Error!void {
    const list = &e.threads.children;
    for (list.items, 0..) |t, i| if (t.id == id) {
        const owner = pageAt(e, t.owner);
        _ = list.swapRemove(i);
        t.join();
        return if (owner) |page| hook(e, page, "workerEnded", &.{.from(id)});
    };
}

fn nameOf(vm: *Vm, area: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(b.scratch(vm), "{s}\x00{s}", .{ try originOf(vm), area });
}

fn areaOf(name: []const u8) []const u8 {
    return name[std.mem.findScalar(u8, name, 0).? + 1 ..];
}

fn originOf(vm: *Vm) Error![]const u8 {
    return site_data.originOf(b.scratch(vm), b.pageOf(vm).ownUrl());
}

pub fn databaseNameOf(vm: *Vm, v: Value) Error![]const u8 {
    return nameOf(vm, try b.string(vm, v));
}

fn spawn(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const page = b.pageOf(vm);
    const s = &e.threads;
    const url = try b.string(vm, c.arg(0));
    if (page.detached or !net.mayAccess(page.ownUrl(), url)) return .int(0);
    if (!s.shared.admit()) return .int(0);
    var is_started = false;
    defer if (!is_started) s.shared.leave();
    try s.children.ensureUnusedCapacity(e.gpa, 1);
    const context = try contextFor(vm, page, url);
    const job = try Message.pack(vm, c.arg(1), .undefined, .undefined);
    const id = e.nextPage();
    const t = Thread.create(s.shared, s.mailbox, page.id, id, context, job) catch |err| {
        var unused = job;
        unused.deinit(s.shared.gpa);
        return if (err == error.OutOfMemory) error.OutOfMemory else .int(0);
    };
    is_started = true;
    s.children.appendAssumeCapacity(t);
    return .from(id);
}

fn contextFor(vm: *Vm, page: *Page, url: []const u8) Error!Thread.Context {
    const e = page.engine;
    const a = b.scratch(vm);
    const is_blob = std.ascii.startsWithIgnoreCase(url, "blob:");
    const inherited = if (page.context) |x| x.controller else if (page.controller) |w| w.id else 0;
    const found = e.threads.shared.controllerOf(url);
    return .{
        .url = url,
        .origin_url = if (is_blob) page.ownUrl() else null,
        .top_site = try Engine.topSiteOf(a, page),
        .is_third_party = try page.isThirdParty(),
        .is_from_secure_page = try sockets.isFromSecurePage(a, page),
        .controller = if (found == 0 and is_blob) inherited else found,
        .cache = Engine.cacheModeFor(page),
        .quiet = e.quiet,
    };
}

fn refuseWhenFull(vm: *Vm, m: *const Mailbox) Error!void {
    if (!m.hasRoom(0)) return b.throwDom(vm, "DataCloneError", "Data cannot be cloned, out of memory.", .{});
}

fn postToWorker(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const t = childAt(e, try vm.toUint32(c.arg(0)));
    if (t) |x| try refuseWhenFull(vm, x.mailbox);
    var message = try Message.pack(vm, c.arg(1), c.arg(2), c.arg(3));
    const live = childAt(e, try vm.toUint32(c.arg(0))) orelse {
        message.deinit(e.threads.shared.gpa);
        return .undefined;
    };
    live.mailbox.post(.{ .from_page = message });
    return .undefined;
}

fn postToOwner(vm: *Vm, c: *const Call) Error!Value {
    const t = b.engineOf(vm).threads.own orelse return .undefined;
    try refuseWhenFull(vm, t.parent);
    const message = try Message.pack(vm, c.arg(0), c.arg(1), c.arg(2));
    t.parent.post(.{ .from_worker = .{ .id = t.id, .message = message } });
    return .undefined;
}

fn stopWorker(vm: *Vm, c: *const Call) Error!Value {
    if (childAt(b.engineOf(vm), try vm.toUint32(c.arg(0)))) |t| t.stop();
    return .undefined;
}

fn closeWorker(vm: *Vm, _: *const Call) Error!Value {
    b.pageOf(vm).is_ending = true;
    return .undefined;
}

fn workerFailed(vm: *Vm, _: *const Call) Error!Value {
    try fail(b.pageOf(vm), null);
    return .undefined;
}

pub fn fail(page: *Page, message: ?[]const u8) Allocator.Error!void {
    const t = page.engine.threads.own orelse return;
    const gpa = t.shared.gpa;
    const text = if (message) |x| try gpa.dupe(u8, x) else null;
    errdefer if (text) |x| gpa.free(x);
    t.parent.post(.{ .failed = .{ .id = t.id, .text = text, .url = try gpa.dupe(u8, page.url) } });
}

fn isPrivate(origin: []const u8) bool {
    return std.mem.eql(u8, origin, "null");
}

fn channelOpen(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    const origin = try originOf(vm);
    if (!isPrivate(origin)) try s.shared.listen(s.mailbox, b.pageOf(vm).id, origin, try b.string(vm, c.arg(0)));
    return .undefined;
}

fn channelClose(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    s.shared.unlisten(s.mailbox, b.pageOf(vm).id, try b.string(vm, c.arg(0)));
    return .undefined;
}

fn channelPost(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    const origin = try originOf(vm);
    const name = try b.string(vm, c.arg(0));
    if (isPrivate(origin) or !s.shared.hasListeners(s.mailbox, origin, name)) return .undefined;
    var message = try Message.pack(vm, c.arg(1), .undefined, .undefined);
    defer message.deinit(s.shared.gpa);
    try s.shared.broadcast(s.mailbox, origin, name, &message);
    return .undefined;
}

pub fn numbers(vm: *Vm, v: Value) Error![]const u32 {
    if (!v.isObject()) return &.{};
    const n: usize = @intCast(try vm.lengthOf(v.asObject()));
    const out = try b.scratch(vm).alloc(u32, n);
    for (out, 0..) |*x, i| x.* = try vm.toUint32(try vm.get(v, .int(@intCast(i))));
    return out;
}

fn databaseLock(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    const page = b.pageOf(vm);
    if (page.detached) return .false;
    const stores = try numbers(vm, c.arg(3));
    const mode: @import("Databases.zig").Mode = if (c.arg(2) == .true) .write else .read;
    return .boolean(try s.shared.databases.lock(try databaseNameOf(vm, c.arg(0)), s.mailbox, page.id, try vm.toUint32(c.arg(1)), mode, stores));
}

fn databaseUnlock(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    s.shared.databases.unlock(try databaseNameOf(vm, c.arg(0)), s.mailbox, b.pageOf(vm).id, try vm.toUint32(c.arg(1)));
    return .undefined;
}

fn databaseRevision(vm: *Vm, c: *const Call) Error!Value {
    return .from(b.engineOf(vm).threads.shared.databases.revision(try databaseNameOf(vm, c.arg(0)), try vm.toUint32(c.arg(1))));
}

fn databaseConnect(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    if (!b.pageOf(vm).detached) try s.shared.databases.connect(try databaseNameOf(vm, c.arg(0)), s.mailbox, b.pageOf(vm).id, try vm.toUint32(c.arg(1)));
    return .undefined;
}

fn databaseDisconnect(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    s.shared.databases.disconnect(try databaseNameOf(vm, c.arg(0)), s.mailbox, b.pageOf(vm).id, try vm.toUint32(c.arg(1)));
    return .undefined;
}

fn databaseOthers(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    return .from(s.shared.databases.others(try databaseNameOf(vm, c.arg(0)), s.mailbox));
}

fn databaseUnanswered(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(b.engineOf(vm).threads.shared.databases.unanswered(try databaseNameOf(vm, c.arg(0))) > 0);
}

fn databaseAsk(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    const new: ?f64 = if (c.arg(2) == .null) null else try vm.toNumber(c.arg(2));
    try s.shared.databases.upgrade(try databaseNameOf(vm, c.arg(0)), s.mailbox, b.pageOf(vm).id, try vm.toNumber(c.arg(1)), new);
    return .undefined;
}

fn databaseTold(vm: *Vm, c: *const Call) Error!Value {
    const s = &b.engineOf(vm).threads;
    s.shared.databases.told(try databaseNameOf(vm, c.arg(0)), s.mailbox);
    return .undefined;
}

fn databaseClaim(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(try b.engineOf(vm).threads.shared.databases.claim(try databaseNameOf(vm, c.arg(0))));
}

pub const functions = [_]@import("../window.zig").NativeEntry{
    .{ "spawnWorker", .{}, spawn },
    .{ "postToWorker", .{}, postToWorker },
    .{ "postToOwner", .{}, postToOwner },
    .{ "stopWorker", .{}, stopWorker },
    .{ "closeWorker", .{}, closeWorker },
    .{ "workerFailed", .{}, workerFailed },
    .{ "channelOpen", .{}, channelOpen },
    .{ "channelClose", .{}, channelClose },
    .{ "channelPost", .{}, channelPost },
    .{ "databaseLock", .{}, databaseLock },
    .{ "databaseUnlock", .{}, databaseUnlock },
    .{ "databaseRevision", .{}, databaseRevision },
    .{ "databaseConnect", .{}, databaseConnect },
    .{ "databaseDisconnect", .{}, databaseDisconnect },
    .{ "databaseOthers", .{}, databaseOthers },
    .{ "databaseUnanswered", .{}, databaseUnanswered },
    .{ "databaseAsk", .{}, databaseAsk },
    .{ "databaseTold", .{}, databaseTold },
    .{ "databaseClaim", .{}, databaseClaim },
} ++ ports.functions;
