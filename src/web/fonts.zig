const std = @import("std");
const Allocator = std.mem.Allocator;
const net = @import("../net.zig");
const Page = @import("../Page.zig");
const css = @import("../css/style.zig");
const js = @import("../js/js.zig");
const woff = @import("../font/woff.zig");
const Library = @import("../font/Library.zig");
const WebFonts = @import("../font/WebFonts.zig");
const Engine = @import("Engine.zig");
const loading = @import("loading.zig");
const workers = @import("workers.zig");
const b = @import("bind.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;
const Entry = WebFonts.Entry;

const Load = struct { page: *Page, entry: *Entry };

pub fn wanted(context: *anyopaque) Allocator.Error!void {
    const page: *Page = @ptrCast(@alignCast(context));
    if (page.fonts_queued or page.detached) return;
    page.fonts_queued = true;
    try page.engine.queue(page, startWanted);
}

pub fn startWanted(page: *Page) Error!void {
    page.fonts_queued = false;
    var i: usize = 0;
    while (i < page.fonts.all.items.len) : (i += 1) {
        const e = page.fonts.all.items[i];
        if (!e.is_wanted or e.state != .unloaded) continue;
        e.state = .loading;
        page.fonts.changed();
        if (page.loader.phase != .complete) {
            e.blocks_load = true;
            page.loader.blockers += 1;
        }
        try tell(page, e, "fontLoading");
        try tryNext(page, e);
        if (page.detached) return;
    }
}

fn tell(page: *Page, e: *const Entry, name: []const u8) Error!void {
    try workers.send(page.engine, page, name, .int(@intCast(e.id)));
}

fn tryNext(page: *Page, e: *Entry) Error!void {
    const a = page.arena.allocator();
    while (e.next_source < e.sources.len) {
        const source = e.sources[e.next_source];
        e.next_source += 1;
        switch (source) {
            .local => |name| if (try page.engine.lib.matchFamily(name, .{ .families = "", .weight = e.weight[0], .italic = e.is_italic, .allowed = .{} })) |face| {
                e.local = face;
                return finish(page, e);
            },
            .url => |reference| {
                const url = net.resolve(a, if (e.base.len > 0) e.base else page.base_url, reference) catch continue;
                if (!net.mayAccess(page.ownUrl(), url)) continue;
                const load = try a.create(Load);
                load.* = .{ .page = page, .entry = e };
                try loading.hold(page, try page.engine.fetch(.{ .url = url, .destination = .font, .mode = .cors, .credentials = .same_origin }, .{ .page = page, .context = load, .notify = arrived }, true));
                return;
            },
        }
    }
    try finish(page, e);
}

fn arrived(context: *anyopaque, r: *Engine.Resource) Error!void {
    const load: *Load = @ptrCast(@alignCast(context));
    const page = load.page;
    if (r.ok() and try page.engine.mayReadAs(page, r)) try adopt(page, load.entry, r.body());
    if (load.entry.font == null) return tryNext(page, load.entry);
    try finish(page, load.entry);
}

fn adopt(page: *Page, e: *Entry, bytes: []const u8) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena.deinit();
    const data = woff.unpack(arena.allocator(), bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidFont => return,
    };
    e.font = try page.engine.lib.adopt(data);
}

fn finish(page: *Page, e: *Entry) Error!void {
    e.state = if (e.font != null or e.local != null) .loaded else .failed;
    page.fonts.changed();
    if (page.fonts.contains(e)) {
        page.rebuild = true;
        page.needs_layout = true;
        page.needs_paint = true;
    }
    try tell(page, e, "fontSettled");
    if (e.blocks_load) {
        e.blocks_load = false;
        try loading.unblock(page);
    }
}

fn entryAt(vm: *Vm, c: *const Call) Error!?*Entry {
    return b.pageOf(vm).fonts.find(try vm.toUint32(c.arg(0)));
}

fn create(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const a = page.arena.allocator();
    var d: WebFonts.Descriptors = .{};
    d.family = try page.keep(try b.string(vm, c.arg(0)));
    d.style = try page.keep(try b.string(vm, c.arg(1)));
    d.weight = try page.keep(try b.string(vm, c.arg(2)));
    d.stretch = try page.keep(try b.string(vm, c.arg(3)));
    d.range = try page.keep(try b.string(vm, c.arg(4)));
    d.display = try page.keep(try b.string(vm, c.arg(5)));
    const bytes = js.typed_array.bytesOf(c.arg(6));
    const sources: []const WebFonts.Source = if (bytes == null) try WebFonts.parseSources(a, try b.string(vm, c.arg(6))) else &.{};
    if (bytes == null and sources.len == 0) return .int(-1);
    const e = try page.fonts.create(d, sources, page.base_url) orelse return .int(0);
    if (bytes) |x| {
        try adopt(page, e, x);
        try finish(page, e);
    }
    return .int(@intCast(e.id));
}

fn request(vm: *Vm, c: *const Call) Error!Value {
    if (try entryAt(vm, c)) |e| try b.pageOf(vm).fonts.want(e);
    return .undefined;
}

fn state(vm: *Vm, c: *const Call) Error!Value {
    const e = try entryAt(vm, c) orelse return .int(3);
    if (e.is_wanted and e.state == .unloaded) return .int(1);
    return .int(@backingInt(e.state));
}

fn include(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const w = &page.fonts;
    const e = try entryAt(vm, c) orelse return .false;
    if (e.key != null) return .false;
    const has = w.contains(e);
    if (has == (c.arg(1) == .true)) return .false;
    if (has) {
        var kept: std.ArrayList(*Entry) = .empty;
        for (w.entries.items) |x| if (x != e) try kept.append(w.arena, x);
        w.entries = kept;
    } else try w.entries.append(w.arena, e);
    w.changed();
    page.rebuild = true;
    page.needs_layout = true;
    page.needs_paint = true;
    return .true;
}

fn list(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    try page.ensureStyle();
    const out = try vm.newArray(&.{});
    for (page.fonts.entries.items) |e| {
        const fields = try vm.newArray(&.{ .int(@intCast(e.id)), .boolean(e.key != null) });
        for ([_][]const u8{ e.text.family, e.text.style, e.text.weight, e.text.stretch, e.text.range, e.text.display }) |t| try fields.push(&vm.heap, try b.text(vm, t));
        try out.push(&vm.heap, .object(fields));
    }
    return .object(out);
}

fn match(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    try page.ensureStyle();
    const a = b.scratch(vm);
    var style: css.Style = .{};
    const parent: css.Style = .{ .font_size = 10, .font_family = "sans-serif" };
    if (!try css.applyFont(a, &style, &parent, try b.string(vm, c.arg(0)))) return .null;
    const found = try page.fonts.matched(a, .{ .families = style.font_family, .weight = style.font_weight, .italic = style.italic }, try b.string(vm, c.arg(1)));
    const out = try vm.newArray(&.{});
    for (found) |e| try out.push(&vm.heap, .int(@intCast(e.id)));
    return .object(out);
}

fn isBusy(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    if (page.loader.phase == .waiting or page.loader.phase == .parsing or page.loader.pending_sheets > 0) return .true;
    if (page.fonts.entries.items.len > 0) try page.ensureLayout();
    for (page.fonts.entries.items) |e| if (e.state == .loading or (e.is_wanted and e.state == .unloaded)) return .true;
    return .false;
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "fontCreate", .{}, create },
    .{ "fontLoad", .{}, request },
    .{ "fontState", .{}, state },
    .{ "fontInclude", .{}, include },
    .{ "fontList", .{}, list },
    .{ "fontMatch", .{}, match },
    .{ "fontsBusy", .{}, isBusy },
};
