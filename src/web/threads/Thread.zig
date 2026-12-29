const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = @import("../../net.zig");
const Page = @import("../../Page.zig");
const Budget = @import("../../js/Budget.zig");
const js = @import("../../js/js.zig");
const Engine = @import("../Engine.zig");
const Mailbox = @import("Mailbox.zig");
const Message = @import("Message.zig");
const Shared = @import("Shared.zig");
const Vm = js.Vm;

const Thread = @This();

arena: std.heap.ArenaAllocator,
shared: *Shared,
parent: *Mailbox,
mailbox: *Mailbox,
id: u32,
owner: u32,
context: Context,
job: ?Message,
budget: Budget,
handle: std.Thread = undefined,
page: ?*Page = null,
mutex: Io.Mutex = .init,
vm: ?*Vm = null,
is_stopping: std.atomic.Value(bool) = .init(false),
is_done: std.atomic.Value(bool) = .init(false),
is_busy: std.atomic.Value(bool) = .init(true),

pub const Context = struct {
    url: []const u8,
    origin_url: ?[]const u8 = null,
    top_site: ?[]const u8,
    is_third_party: bool,
    is_from_secure_page: bool,
    controller: u32,
    cache: net.Cache.Mode = .default,
    quiet: bool = false,
};

const stack_values = 1 << 18;
const gc_threshold = 32 << 20;

pub fn create(shared: *Shared, parent: *Mailbox, owner: u32, id: u32, context: Context, job: Message) !*Thread {
    const gpa = shared.gpa;
    const t = try gpa.create(Thread);
    errdefer gpa.destroy(t);
    const mailbox = try Mailbox.createWithWake(gpa, shared.io, &shared.memory);
    errdefer mailbox.release();
    t.* = .{
        .arena = .init(gpa),
        .shared = shared,
        .parent = parent,
        .mailbox = mailbox,
        .id = id,
        .owner = owner,
        .context = context,
        .job = job,
        .budget = .{ .backing = gpa, .limit = shared.limits.memory, .parent = &shared.memory },
    };
    errdefer t.arena.deinit();
    const a = t.arena.allocator();
    t.context.url = try a.dupe(u8, context.url);
    if (context.origin_url) |x| t.context.origin_url = try a.dupe(u8, x);
    if (context.top_site) |x| t.context.top_site = try a.dupe(u8, x);
    _ = parent.retain();
    errdefer parent.release();
    t.handle = try std.Thread.spawn(.{}, run, .{t});
    return t;
}

pub fn stop(t: *Thread) void {
    t.is_stopping.store(true, .seq_cst);
    {
        t.mutex.lockUncancelable(t.shared.io);
        defer t.mutex.unlock(t.shared.io);
        if (t.vm) |vm| vm.stop();
    }
    t.mailbox.ring();
}

pub fn join(t: *Thread) void {
    t.handle.join();
    const gpa = t.shared.gpa;
    if (t.job) |*x| x.deinit(gpa);
    t.shared.leave();
    t.mailbox.release();
    t.parent.release();
    t.arena.deinit();
    gpa.destroy(t);
}

pub fn isWorking(t: *Thread) bool {
    return !t.is_done.load(.acquire) and (t.is_busy.load(.acquire) or !t.mailbox.isEmpty());
}

fn expose(t: *Thread, vm: ?*Vm) void {
    t.mutex.lockUncancelable(t.shared.io);
    defer t.mutex.unlock(t.shared.io);
    t.vm = vm;
    if (vm) |x| if (t.is_stopping.load(.seq_cst)) x.stop();
}

fn run(t: *Thread) void {
    t.work() catch |err| if (err != error.Terminated) t.fail(@errorName(err));
    t.mailbox.close();
    const parent = t.parent.retain();
    defer parent.release();
    const id = t.id;
    t.is_done.store(true, .release);
    parent.post(.{ .ended = id });
}

fn fail(t: *Thread, name: []const u8) void {
    const gpa = t.shared.gpa;
    const text = std.fmt.allocPrint(gpa, "Uncaught {s}: the worker was stopped", .{name}) catch return;
    const url = gpa.dupe(u8, t.context.url) catch return gpa.free(text);
    t.parent.post(.{ .failed = .{ .id = t.id, .text = text, .url = url } });
}

fn work(t: *Thread) !void {
    if (t.is_stopping.load(.seq_cst)) return;
    const e = try Engine.createForWorker(t);
    defer e.destroy();
    t.expose(e.vm);
    defer t.expose(null);
    if (t.is_stopping.load(.seq_cst)) return;
    try t.shared.register(t.mailbox);
    e.vm.enterNative();
    const page = try Page.createWorker(e, t.context.url, &t.context);
    t.page = page;
    e.enter(page);
    var job = t.job.?;
    t.job = null;
    defer job.deinit(t.shared.gpa);
    if (try job.unpack(e.vm)) |given| _ = try e.callback(try e.vm.getNamed(page.prelude, "boot"), .undefined, &.{try e.vm.get(given, .int(0))});
    while (true) {
        try e.turn();
        if (page.is_ending or t.is_stopping.load(.seq_cst)) return;
        const wait = e.timeout();
        if (wait) |ms| if (ms <= 0) continue;
        const is_idle = e.loads.items.len == 0 and e.threads.asks.count() == 0 and !e.hasBusyWorkers() and (wait orelse 1000) > 100;
        t.is_busy.store(!is_idle, .release);
        t.mailbox.wait(wait);
        t.is_busy.store(true, .release);
    }
}

pub fn options(t: *Thread) Vm.Options {
    return .{ .stack_size = stack_values, .least_threshold = gc_threshold, .marking = t.shared.gpa, .budget = &t.budget };
}

const Fetch = struct {
    e: *Engine,
    arena: Allocator,
    request: net.Request,
    mailbox: *Mailbox,
    result: anyerror!net.Response = error.Unexpected,
    is_done: std.atomic.Value(bool) = .init(false),

    fn run(f: *Fetch) void {
        f.result = net.send(f.arena, f.e.client, f.e.jar(), f.request);
        f.is_done.store(true, .release);
        f.mailbox.ring();
    }
};

pub fn sendNow(e: *Engine, arena: Allocator, request: net.Request) anyerror!net.Response {
    const t = e.threads.own orelse return net.send(arena, e.client, e.jar(), request);
    var f: Fetch = .{ .e = e, .arena = arena, .request = request, .mailbox = t.mailbox };
    var future = e.io.concurrent(Fetch.run, .{&f}) catch return net.send(arena, e.client, e.jar(), request);
    while (!f.is_done.load(.acquire)) {
        if (e.vm.isStopped()) {
            future.cancel(e.io);
            return error.Terminated;
        }
        t.mailbox.wait(100);
    }
    future.await(e.io);
    return f.result;
}
