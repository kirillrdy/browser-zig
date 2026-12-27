const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("Image.zig");
const Page = @import("Page.zig");
const TextField = @import("TextField.zig");
const Ui = @import("Ui.zig");
const net = @import("net.zig");
const Engine = @import("web/Engine.zig");
const Input = @import("web/input.zig");
const contexts = @import("web/tabs.zig");

const Tab = @This();

gpa: Allocator,
engine: *Engine,
core: *contexts.Tab,
input: Input,

arriving: Navigation = .push,
history: std.ArrayList(Entry) = .empty,
history_index: usize = 0,
restore: ?[2]f32 = null,
title: std.ArrayList(u8) = .empty,
shown_url: []const u8 = "",
icon_page: u32 = 0,

zoom: f32 = 1,
address: TextField = .{},
address_focused: bool = false,
clearing: enum { no, asking, done } = .no,
changed: bool = true,
has_arrived: bool = false,
was_loading: bool = false,
is_asked_by_page: bool = false,

label: std.ArrayList(u8) = .empty,
label_fits: [2]f32 = .{ 0, 0 },

const max_title = 300;

pub const Entry = struct { url: []const u8, scroll: [2]f32 = .{ 0, 0 } };

pub const Navigation = union(enum) {
    push,
    replace,
    traverse: usize,
};

pub const Closed = struct {
    history: std.ArrayList(Entry),
    index: usize,
    zoom: f32,

    pub fn deinit(c: *Closed, gpa: Allocator) void {
        freeEntries(gpa, c.history.items);
        c.history.deinit(gpa);
    }
};

fn freeEntries(gpa: Allocator, entries: []const Entry) void {
    for (entries) |h| gpa.free(h.url);
}

pub fn create(gpa: Allocator, engine: *Engine, core: *contexts.Tab) Allocator.Error!*Tab {
    const t = try gpa.create(Tab);
    errdefer gpa.destroy(t);
    t.* = .{ .gpa = gpa, .engine = engine, .core = core, .input = .{ .engine = engine } };
    if (core.page) |p| {
        try t.record(p.url);
        try t.address.set(gpa, p.url);
        t.shown_url = p.url;
    }
    return t;
}

pub fn destroy(t: *Tab) void {
    contexts.close(t.engine, t.core);
    t.input.deinit();
    freeEntries(t.gpa, t.history.items);
    t.history.deinit(t.gpa);
    t.title.deinit(t.gpa);
    t.label.deinit(t.gpa);
    t.address.text.deinit(t.gpa);
    t.gpa.destroy(t);
}

pub fn takeHistory(t: *Tab) ?Closed {
    if (t.history.items.len == 0) return null;
    t.saveScroll();
    defer t.history = .empty;
    return .{ .history = t.history, .index = t.history_index, .zoom = t.zoom };
}

pub fn page(t: *const Tab) ?*Page {
    const p = t.core.page orelse return null;
    return if (p.loader.phase == .waiting) null else p;
}

pub fn isLoading(t: *const Tab) bool {
    if (t.core.next != null) return true;
    return if (t.core.page) |p| p.loader.phase != .complete else false;
}

pub fn icon(t: *const Tab) ?*const Image {
    const r = t.core.icon orelse return null;
    return r.image;
}

pub fn navigate(t: *Tab, to: Engine.Destination, how: Navigation) !void {
    t.arriving = how;
    if (!t.address_focused and (!t.is_asked_by_page or t.core.page == null)) try t.address.set(t.gpa, to.url);
    t.changed = true;
    try contexts.load(t.engine, t.core, to);
}

pub fn stopLoading(t: *Tab) void {
    contexts.stopLoading(t.core);
    t.changed = true;
}

fn record(t: *Tab, url: []const u8) Allocator.Error!void {
    const keep = if (t.history.items.len == 0) 0 else t.history_index + 1;
    const kept = try t.gpa.dupe(u8, url);
    errdefer t.gpa.free(kept);
    freeEntries(t.gpa, t.history.items[keep..]);
    t.history.shrinkRetainingCapacity(keep);
    try t.history.append(t.gpa, .{ .url = kept });
    t.history_index = keep;
    t.core.history_length = t.history.items.len;
}

pub fn follow(t: *Tab) !void {
    if (t.core.navigation) |wanted| {
        t.core.navigation = null;
        t.is_asked_by_page = true;
        defer t.is_asked_by_page = false;
        switch (wanted) {
            .push => |to| try t.navigate(to, .push),
            .replace => |to| try t.navigate(to, .replace),
            .reload => try t.reload(.no_cache),
            .traverse => |delta| try t.travel(delta),
        }
    }
    if (t.core.next) |next| if (next.loader.phase != .waiting) try t.arrive();
    if (t.core.icon_changed) {
        t.core.icon_changed = false;
        t.changed = true;
    }
    if (t.was_loading != t.isLoading()) {
        t.was_loading = !t.was_loading;
        t.changed = true;
    }
    const p = t.page() orelse return;
    try t.updateAddress(p);
    try t.updateTitle(p);
    if (p.loader.phase != .complete) return;
    if (t.restore) |to| {
        t.restore = null;
        if (p.scroll[1] == 0) try p.scrollTo(to[0], to[1]);
    }
    if (t.icon_page != p.id) {
        t.icon_page = p.id;
        try contexts.askForIcon(t.engine, t.core);
    }
}

fn arrive(t: *Tab) !void {
    t.saveScroll();
    try contexts.commit(t.engine, t.core);
    t.restore = null;
    switch (t.arriving) {
        .push => try t.record(t.core.page.?.url),
        .replace => if (t.history.items.len == 0) try t.record(t.core.page.?.url),
        .traverse => |index| {
            t.history_index = index;
            t.restore = t.history.items[index].scroll;
        },
    }
    t.shown_url = "";
    t.clearing = .no;
    t.changed = true;
    t.has_arrived = true;
}

fn updateAddress(t: *Tab, p: *Page) !void {
    if (t.shown_url.ptr == p.url.ptr) return;
    t.shown_url = p.url;
    const entry = &t.history.items[t.history_index];
    const copy = try t.gpa.dupe(u8, p.url);
    t.gpa.free(entry.url);
    entry.url = copy;
    if (!t.address_focused and t.core.next == null) try t.address.set(t.gpa, p.url);
    t.changed = true;
}

fn updateTitle(t: *Tab, p: *Page) !void {
    if (std.mem.eql(u8, t.title.items, p.title)) return;
    t.title.clearRetainingCapacity();
    try t.title.appendSlice(t.gpa, p.title);
    t.label_fits = .{ 0, 0 };
    t.changed = true;
}

fn saveScroll(t: *Tab) void {
    const p = t.core.page orelse return;
    if (t.history_index < t.history.items.len) t.history.items[t.history_index].scroll = p.scroll;
}

fn canTravel(t: *Tab, delta: i32) bool {
    if (t.core.page) |p| {
        const inner = @as(i64, @intCast(p.entry)) + delta;
        if (inner >= 0 and inner < p.entries.items.len) return true;
    }
    const outer = @as(i64, @intCast(t.history_index)) + delta;
    return outer >= 0 and outer < t.history.items.len;
}

pub fn go(t: *Tab, delta: i32) !void {
    if (!t.canTravel(delta)) return;
    t.changed = true;
    if (t.page()) |p| try p.traverse(delta) else try t.travel(delta);
}

fn travel(t: *Tab, delta: i32) !void {
    const outer = @as(i64, @intCast(t.history_index)) + delta;
    if (outer >= 0 and outer < t.history.items.len) try t.travelTo(@intCast(outer));
}

pub fn travelTo(t: *Tab, index: usize) !void {
    try t.navigate(.{ .url = t.history.items[index].url, .cache = .force_cache }, .{ .traverse = index });
}

pub fn reload(t: *Tab, cache: net.Cache.Mode) !void {
    t.saveScroll();
    if (t.history.items.len > 0) try t.navigate(.{ .url = t.history.items[t.history_index].url, .cache = cache }, .{ .traverse = t.history_index });
}

pub fn labelFor(t: *Tab, ui: Ui, width: f32) ![]const u8 {
    if (t.label_fits[0] == width and t.label_fits[1] == ui.scale) return t.label.items;
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const clean = try plainTitle(a, t.title.items);
    const cut = try ui.cut(a, if (clean.len > 0) clean else try plainTitle(a, t.shortAddress()), width);
    t.label.clearRetainingCapacity();
    try t.label.appendSlice(t.gpa, cut);
    t.label_fits = if (t.title.items.len > 0) .{ width, ui.scale } else .{ 0, 0 };
    return t.label.items;
}

fn shortAddress(t: *const Tab) []const u8 {
    const url = if (t.page()) |p| p.url else t.address.text.items;
    if (url.len == 0 or std.mem.startsWith(u8, url, "about:")) return "New page";
    const start = std.mem.find(u8, url, "://") orelse return url;
    return url[start + 3 ..];
}

fn plainTitle(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = (std.unicode.Wtf8View.init(text[0..@min(text.len, 8 * max_title)]) catch return "").iterator();
    var count: usize = 0;
    while (it.nextCodepointSlice()) |c| {
        const code = std.unicode.wtf8Decode(c) catch continue;
        switch (code) {
            0...0x20, 0x7F...0xA0, 0x2028, 0x2029 => {
                if (out.items.len > 0 and out.getLast() != ' ') try out.append(a, ' ');
                continue;
            },
            0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xD800...0xDFFF => continue,
            else => {},
        }
        try out.appendSlice(a, c);
        count += 1;
        if (count == max_title) break;
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

test plainTitle {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a b", try plainTitle(a, " \n a\t\x00\u{202E} b \n"));
    try std.testing.expectEqualStrings("", try plainTitle(a, "\xff"));
    const long: [5000][2]u8 = @splat("\u{e9}".*);
    try std.testing.expectEqual(2 * max_title, (try plainTitle(a, @ptrCast(&long))).len);
}
