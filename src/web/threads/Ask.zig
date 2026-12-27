const std = @import("std");
const Allocator = std.mem.Allocator;
const net = @import("../../net.zig");
const Engine = @import("../Engine.zig");
const workers = @import("../workers.zig");
const Mailbox = @import("Mailbox.zig");

const Ask = @This();

arena: std.heap.ArenaAllocator,
from: *Mailbox,
id: u32,
client: u32,
controller: u32,
request: net.Request,
result: union(enum) {
    declined,
    failed: anyerror,
    answered: struct { response: net.Response, is_opaque: bool },
} = .declined,

pub fn send(e: *Engine, r: *Engine.Resource, controller: u32) Allocator.Error!void {
    const t = &e.threads;
    const ask = try t.shared.gpa.create(Ask);
    ask.* = .{ .arena = .init(t.shared.gpa), .from = t.mailbox.retain(), .id = t.next_ask, .client = r.client orelse 0, .controller = controller, .request = undefined };
    errdefer ask.destroy();
    ask.request = try copyRequest(ask.arena.allocator(), r.request);
    try t.asks.put(e.gpa, ask.id, r);
    t.next_ask += 1;
    r.refs += 1;
    t.shared.root.threads.mailbox.post(.{ .ask = ask });
}

pub fn copyRequest(a: Allocator, q: net.Request) Allocator.Error!net.Request {
    var out = q;
    out.url = try a.dupe(u8, q.url);
    out.method = try a.dupe(u8, q.method);
    if (q.body) |x| out.body = try a.dupe(u8, x);
    if (q.initiator) |x| out.initiator = try a.dupe(u8, x);
    const headers = try a.alloc(std.http.Header, q.headers.len);
    for (headers, q.headers) |*to, x| to.* = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
    out.headers = headers;
    if (q.partition) |*p| {
        if (p.top) |x| out.partition.?.top = try a.dupe(u8, x);
        if (p.frame) |x| out.partition.?.frame = try a.dupe(u8, x);
    }
    return out;
}

pub fn destroy(ask: *Ask) void {
    const gpa = ask.arena.child_allocator;
    ask.from.release();
    ask.arena.deinit();
    gpa.destroy(ask);
}

fn give(ask: *Ask) void {
    const to = ask.from.retain();
    defer to.release();
    to.post(.{ .answer = ask });
}

pub fn decline(ask: *Ask) void {
    ask.result = .declined;
    ask.give();
}

pub fn answer(ask: *Ask, r: *const Engine.Resource) void {
    ask.fill(r) catch {
        ask.result = .{ .failed = error.OutOfMemory };
    };
    ask.give();
}

fn fill(ask: *Ask, r: *const Engine.Resource) Allocator.Error!void {
    const response = r.response orelse {
        ask.result = .{ .failed = r.failure orelse error.Unexpected };
        return;
    };
    ask.result = .{ .answered = .{ .response = try copyResponse(ask.arena.allocator(), response), .is_opaque = r.is_opaque } };
}

fn copyResponse(a: Allocator, x: net.Response) Allocator.Error!net.Response {
    var out = x;
    out.url = try a.dupe(u8, x.url);
    out.headers = try a.dupe(u8, x.headers);
    out.content_type = try a.dupe(u8, x.content_type);
    out.body = try a.dupe(u8, x.body);
    out.cleared = &.{};
    return out;
}

pub fn serve(e: *Engine, ask: *Ask) Allocator.Error!void {
    const worker = workers.listenerAt(e, ask.controller) catch |err| {
        ask.decline();
        return err;
    } orelse return ask.decline();
    const r = e.gpa.create(Engine.Resource) catch |err| {
        ask.decline();
        return err;
    };
    r.* = .{ .engine = e, .arena = .init(e.gpa), .request = ask.request, .cached = false, .client = ask.client, .ask = ask };
    try workers.intercept(e, worker, r);
}

pub fn declineWith(ask: *Ask, r: *const Engine.Resource) void {
    const a = ask.arena.allocator();
    ask.request = copyRequest(a, r.request) catch return ask.decline();
    ask.decline();
}

pub fn receive(e: *Engine, ask: *Ask) Allocator.Error!void {
    const entry = e.threads.asks.fetchRemove(ask.id) orelse return;
    const r = entry.value;
    defer r.release();
    const a = r.arena.allocator();
    switch (ask.result) {
        .declined => {
            r.request = try copyRequest(a, ask.request);
            return e.download(r);
        },
        .failed => |err| r.failure = err,
        .answered => |x| {
            r.response = try copyResponse(a, x.response);
            r.from_worker = true;
            r.is_opaque = x.is_opaque;
        },
    }
    try e.complete(r);
}
