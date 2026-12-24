//! The browser window: toolbar, navigation, history and input handling.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const Canvas = @import("Canvas.zig");
const Color = @import("css/color.zig").Color;
const Library = @import("font/Library.zig");
const Page = @import("Page.zig");
const css = @import("css/style.zig");
const Painter = @import("paint.zig").Painter;
const keys = @import("keys.zig");
const net = @import("net.zig");
const wayland = @import("wayland.zig");

const Browser = @This();

gpa: Allocator,
io: Io,
client: *std.http.Client,
lib: *Library,
window: *wayland.Window,
/// An eventfd that loading tasks signal to interrupt `poll`.
wake: posix.fd_t,

page: ?*Page = null,
loading: ?*Loading = null,
history: std.ArrayList(HistoryEntry) = .empty,
history_index: usize = 0,

scroll: f32 = 0,
zoom: f32 = 1,
needs_layout: bool = false,
needs_paint: bool = true,
quit: bool = false,

address: TextField = .{},
address_focused: bool = false,
mouse: ?[2]f32 = null,
mouse_down: ?Target = null,
/// Where on the scrollbar thumb a drag started.
drag_offset: f32 = 0,
hovered_link: ?[]const u8 = null,
modifiers: wayland.Modifiers = .{},
repeat_rate: u32 = 25,
repeat_delay_ms: u32 = 400,
repeat: ?struct { code: u32, at_ms: i64 } = null,

const toolbar_height = 40;
const button_width = 36;
const scrollbar_width = 12;

const HistoryEntry = struct { url: []const u8, scroll: f32 = 0 };

const Navigation = union(enum) {
    push,
    /// Reload, or move to an existing history entry.
    traverse: usize,
};

const Loading = struct {
    url: []const u8,
    navigation: Navigation,
    viewport: css.Viewport,
    future: Io.Future(error{ OutOfMemory, Canceled }!*Page),
    done: std.atomic.Value(bool) = .init(false),
};

const Target = union(enum) { back, forward, reload, address, scrollbar, content: ?[]const u8 };

pub fn run(gpa: Allocator, io: Io, client: *std.http.Client, lib: *Library, window: *wayland.Window, url: []const u8) !void {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    var b: Browser = .{ .gpa = gpa, .io = io, .client = client, .lib = lib, .window = window, .wake = @intCast(rc) };
    defer b.deinit();
    try b.navigate(url, .push);
    while (!b.quit) try b.step();
}

fn deinit(b: *Browser) void {
    b.stopLoading();
    if (b.page) |p| p.deinit();
    for (b.history.items) |h| b.gpa.free(h.url);
    b.history.deinit(b.gpa);
    b.address.text.deinit(b.gpa);
    if (b.hovered_link) |l| b.gpa.free(l);
    if (b.mouse_down) |t| b.freeTarget(t);
    _ = linux.close(b.wake);
}

/// Waits for something to happen, handles it, and repaints if necessary.
fn step(b: *Browser) !void {
    if (b.needs_layout) try b.relayout();
    if (b.needs_paint) if (try b.window.acquire()) |buffer| {
        b.needs_paint = false;
        try b.paint(buffer);
        try b.window.present(buffer);
    };
    try b.window.flush();

    var fds = [_]posix.pollfd{
        .{ .fd = b.window.handle(), .events = posix.POLL.IN },
        .{ .fd = b.wake, .events = posix.POLL.IN },
    };
    const timeout: i32 = if (b.repeat) |r| @intCast(std.math.clamp(r.at_ms - b.now(), 0, 10_000)) else -1;
    _ = try posix.poll(&fds, timeout);

    if (fds[0].revents != 0) {
        try b.window.receive();
        var i: usize = 0;
        while (i < b.window.events.items.len) : (i += 1) try b.handle(b.window.events.items[i]);
        b.window.events.clearRetainingCapacity();
    }
    if (fds[1].revents != 0) {
        var count: u64 = 0;
        _ = linux.read(b.wake, std.mem.asBytes(&count), 8);
    }
    try b.finishLoading();
    if (b.repeat) |r| if (b.now() >= r.at_ms) {
        b.repeat = .{ .code = r.code, .at_ms = b.now() + @divTrunc(1000, @max(1, b.repeat_rate)) };
        try b.keyPressed(r.code);
    };
}

fn now(b: *Browser) i64 {
    return Io.Clock.awake.now(b.io).toMilliseconds();
}

fn handle(b: *Browser, event: wayland.Event) !void {
    switch (event) {
        .resize => {
            b.needs_layout = true;
            b.needs_paint = true;
        },
        .frame => {},
        .close => b.quit = true,
        .pointer_move => |p| try b.pointerMoved(.{ p.x, p.y }),
        .pointer_leave => {
            b.mouse = null;
            try b.setHoveredLink(null);
        },
        .button => |button| try b.buttonEvent(button.code, button.pressed),
        .scroll => |distance| b.scrollBy(distance / b.zoom),
        .key => |key| {
            if (key.pressed) {
                b.repeat = if (b.repeat_rate > 0) .{ .code = key.code, .at_ms = b.now() + b.repeat_delay_ms } else null;
                try b.keyPressed(key.code);
            } else if (b.repeat) |r| {
                if (r.code == key.code) b.repeat = null;
            }
        },
        .modifiers => |m| b.modifiers = m,
        .keyboard_leave => b.repeat = null,
        .repeat_info => |info| {
            b.repeat_rate = info.rate;
            b.repeat_delay_ms = info.delay_ms;
        },
    }
}

// --- Navigation ---

fn navigate(b: *Browser, url: []const u8, navigation: Navigation) !void {
    const document_url, const fragment = net.splitFragment(url);
    if (navigation == .push and fragment != null) if (b.page) |page| {
        if (std.mem.eql(u8, page.url, document_url)) {
            b.stopLoading();
            try b.pushHistory(url);
            try b.address.set(b.gpa, url);
            b.scrollToFragment(fragment.?);
            b.needs_paint = true;
            return;
        }
    };
    b.stopLoading();
    const l = try b.gpa.create(Loading);
    errdefer b.gpa.destroy(l);
    l.* = .{ .url = try b.gpa.dupe(u8, url), .navigation = navigation, .viewport = b.viewport(), .future = undefined };
    errdefer b.gpa.free(l.url);
    l.future = try b.io.concurrent(loadTask, .{ b.gpa, b.client, l, b.wake });
    b.loading = l;
    try b.address.set(b.gpa, url);
    b.needs_paint = true;
}

fn loadTask(gpa: Allocator, client: *std.http.Client, l: *Loading, wake: posix.fd_t) error{ OutOfMemory, Canceled }!*Page {
    defer {
        l.done.store(true, .release);
        _ = linux.write(wake, std.mem.asBytes(&@as(u64, 1)), 8);
    }
    return Page.load(gpa, client, l.url, l.viewport);
}

fn stopLoading(b: *Browser) void {
    const l = b.loading orelse return;
    b.loading = null;
    if (l.future.cancel(b.io)) |page| page.deinit() else |_| {}
    b.gpa.free(l.url);
    b.gpa.destroy(l);
    b.needs_paint = true;
}

/// Switches to the page being loaded once it is ready.
fn finishLoading(b: *Browser) !void {
    const l = b.loading orelse return;
    if (!l.done.load(.acquire)) return;
    b.loading = null;
    defer {
        b.gpa.free(l.url);
        b.gpa.destroy(l);
    }
    const page = try l.future.await(b.io);
    if (b.page) |old| {
        if (l.navigation == .push) b.saveScroll();
        old.deinit();
    }
    b.page = page;
    b.scroll = 0;
    // Redirects change the address, but keep the requested fragment.
    _, const fragment = net.splitFragment(l.url);
    const url = if (fragment) |f| try std.fmt.allocPrint(b.gpa, "{s}#{s}", .{ page.url, f }) else try b.gpa.dupe(u8, page.url);
    defer b.gpa.free(url);
    switch (l.navigation) {
        .push => try b.pushHistory(url),
        .traverse => |index| b.history_index = index,
    }
    if (!b.address_focused) try b.address.set(b.gpa, url);
    try b.window.setTitle(page.title);
    try b.relayout();
    if (l.navigation == .traverse) {
        b.scroll = b.history.items[b.history_index].scroll;
        b.clampScroll();
    } else if (fragment) |f| b.scrollToFragment(f);
    try b.updateHover();
    b.needs_paint = true;
}

fn pushHistory(b: *Browser, url: []const u8) !void {
    b.saveScroll();
    const keep = if (b.history.items.len == 0) 0 else b.history_index + 1;
    for (b.history.items[keep..]) |h| b.gpa.free(h.url);
    b.history.shrinkRetainingCapacity(keep);
    try b.history.ensureUnusedCapacity(b.gpa, 1);
    b.history.appendAssumeCapacity(.{ .url = try b.gpa.dupe(u8, url) });
    b.history_index = keep;
}

fn saveScroll(b: *Browser) void {
    if (b.history_index < b.history.items.len) b.history.items[b.history_index].scroll = b.scroll;
}

fn goBack(b: *Browser) !void {
    if (b.history_index > 0) try b.traverse(b.history_index - 1);
}

fn goForward(b: *Browser) !void {
    if (b.history_index + 1 < b.history.items.len) try b.traverse(b.history_index + 1);
}

fn traverse(b: *Browser, index: usize) !void {
    b.saveScroll();
    try b.navigate(b.history.items[index].url, .{ .traverse = index });
}

fn reload(b: *Browser) !void {
    if (b.history.items.len > 0) try b.traverse(b.history_index);
}

fn followLink(b: *Browser, url: []const u8) !void {
    const schemes = [_][]const u8{ "http:", "https:", "file:", "about:" };
    for (schemes) |s| {
        if (std.ascii.startsWithIgnoreCase(url, s)) break;
    } else return; // mailto:, javascript: and the like.
    const from = if (b.page) |p| p.url else "about:";
    if (net.mayAccess(from, url)) try b.navigate(url, .push);
}

// --- Geometry ---

fn relayout(b: *Browser) !void {
    b.needs_layout = false;
    b.needs_paint = true;
    const page = b.page orelse return;
    try page.relayout(b.lib, b.viewport());
    b.clampScroll();
}

/// Size of the content area in CSS pixels.
fn viewport(b: *Browser) css.Viewport {
    return .{
        .width = @max(1, (@as(f32, @floatFromInt(b.window.width)) - scrollbar_width) / b.zoom),
        .height = b.viewHeight(),
    };
}

/// Height of the content area in CSS pixels.
fn viewHeight(b: *Browser) f32 {
    return @max(1, (@as(f32, @floatFromInt(b.window.height)) - toolbar_height) / b.zoom);
}

fn maxScroll(b: *Browser) f32 {
    const page = b.page orelse return 0;
    return @max(0, page.tree.height - b.viewHeight());
}

fn clampScroll(b: *Browser) void {
    b.scroll = std.math.clamp(b.scroll, 0, b.maxScroll());
}

fn scrollTo(b: *Browser, y: f32) void {
    const before = b.scroll;
    b.scroll = y;
    b.clampScroll();
    if (b.scroll != before) b.needs_paint = true;
}

fn scrollBy(b: *Browser, distance: f32) void {
    b.scrollTo(b.scroll + distance);
}

fn scrollToFragment(b: *Browser, fragment: []const u8) void {
    const page = b.page orelse return;
    if (fragment.len == 0) return b.scrollTo(0);
    var buf: [512]u8 = undefined;
    if (fragment.len > buf.len) return;
    const name = std.Uri.percentDecodeBackwards(&buf, fragment);
    const node = page.document.findFragment(name) orelse {
        if (std.ascii.eqlIgnoreCase(name, "top")) b.scrollTo(0);
        return;
    };
    if (page.tree.top(node)) |y| b.scrollTo(y);
}

/// Scrollbar thumb as offset and length in window pixels, or null if everything fits.
fn thumb(b: *Browser) ?[2]f32 {
    const max = b.maxScroll();
    if (max <= 0) return null;
    const track = @as(f32, @floatFromInt(b.window.height)) - toolbar_height;
    const length = @max(24, track * b.viewHeight() / (max + b.viewHeight()));
    return .{ toolbar_height + (track - length) * b.scroll / max, length };
}

// --- Pointer ---

/// What is under a point. The caller owns the URL in a `.content` target.
fn targetAt(b: *Browser, p: [2]f32) !Target {
    const x, const y = p;
    if (y < toolbar_height) {
        if (x < button_width) return .back;
        if (x < 2 * button_width) return .forward;
        if (x < 3 * button_width) return .reload;
        return .address;
    }
    if (x >= @as(f32, @floatFromInt(b.window.width)) - scrollbar_width) return .scrollbar;
    const page = b.page orelse return .{ .content = null };
    const node = page.tree.hit(x / b.zoom, (y - toolbar_height) / b.zoom + b.scroll) orelse return .{ .content = null };
    var scratch: std.heap.ArenaAllocator = .init(b.gpa);
    defer scratch.deinit();
    const link = try page.linkAt(scratch.allocator(), node) orelse return .{ .content = null };
    return .{ .content = try b.gpa.dupe(u8, link) };
}

fn freeTarget(b: *Browser, t: Target) void {
    if (t == .content) if (t.content) |url| b.gpa.free(url);
}

fn pointerMoved(b: *Browser, p: [2]f32) !void {
    b.mouse = p;
    if (b.mouse_down) |t| if (t == .scrollbar) {
        if (b.thumb()) |bar| {
            const track = @as(f32, @floatFromInt(b.window.height)) - toolbar_height - bar[1];
            if (track > 0) b.scrollTo((p[1] - b.drag_offset - toolbar_height) / track * b.maxScroll());
        }
        return;
    };
    try b.updateHover();
}

fn updateHover(b: *Browser) !void {
    const target = try b.targetAt(b.mouse orelse return);
    try b.window.setCursor(switch (target) {
        .address => .text,
        .content => |link| if (link != null) .pointer else .default,
        else => .default,
    });
    try b.setHoveredLink(if (target == .content) target.content else null);
}

/// Takes ownership of `link`.
fn setHoveredLink(b: *Browser, link: ?[]const u8) !void {
    const same = if (link) |new| (if (b.hovered_link) |old| std.mem.eql(u8, new, old) else false) else b.hovered_link == null;
    if (!same) b.needs_paint = true;
    if (b.hovered_link) |old| b.gpa.free(old);
    b.hovered_link = link;
}

fn buttonEvent(b: *Browser, code: u32, pressed: bool) !void {
    if (code == keys.button_back and pressed) return b.goBack();
    if (code == keys.button_forward and pressed) return b.goForward();
    if (code != keys.button_left) return;
    const p = b.mouse orelse return;
    const target = try b.targetAt(p);
    const was_down = b.mouse_down;
    b.mouse_down = null;
    defer if (was_down) |t| b.freeTarget(t);

    if (pressed) {
        b.mouse_down = target;
        if (b.address_focused != (target == .address)) {
            b.address_focused = target == .address;
            b.address.all_selected = b.address_focused;
            b.needs_paint = true;
        } else if (target == .address) {
            b.address.all_selected = false;
            b.address.cursor = b.address.text.items.len;
            b.needs_paint = true;
        }
        if (target == .scrollbar) if (b.thumb()) |bar| {
            const on_thumb = p[1] >= bar[0] and p[1] < bar[0] + bar[1];
            b.drag_offset = if (on_thumb) p[1] - bar[0] else bar[1] / 2;
            try b.pointerMoved(p);
        };
        return;
    }
    defer b.freeTarget(target);
    const down = was_down orelse return;
    switch (target) {
        .back => if (down == .back) try b.goBack(),
        .forward => if (down == .forward) try b.goForward(),
        .reload => if (down == .reload) {
            if (b.loading != null) b.stopLoading() else try b.reload();
        },
        .content => |link| if (down == .content) {
            const url = link orelse return b.toggleDetails(p);
            // Releasing over a different link than was pressed is not a click.
            if (down.content) |d| if (std.mem.eql(u8, d, url)) try b.followLink(url);
        },
        else => {},
    }
}

/// Opens or closes the `<details>` whose summary is at a point.
fn toggleDetails(b: *Browser, p: [2]f32) !void {
    const page = b.page orelse return;
    const hit = page.tree.hit(p[0] / b.zoom, (p[1] - toolbar_height) / b.zoom + b.scroll) orelse return;
    // Layout only hands out const nodes, but the document is ours to change.
    const summary = @constCast(hit).closest(.summary) orelse return;
    const details = summary.parent orelse return;
    if (!details.isTag(.details)) return;
    if (details.attr("open") != null) details.removeAttribute("open") else try details.setAttribute(page.arena.allocator(), "open", "");
    b.needs_layout = true;
}

// --- Keyboard ---

fn keyPressed(b: *Browser, code: u32) !void {
    const m = b.modifiers;
    if (m.ctrl) switch (keys.character(code, false) orelse 0) {
        'l' => {
            b.address_focused = true;
            b.address.all_selected = true;
            b.needs_paint = true;
            return;
        },
        'r' => return b.reload(),
        'q', 'w' => {
            b.quit = true;
            return;
        },
        '=', '+' => return b.setZoom(b.zoom * 1.1),
        '-' => return b.setZoom(b.zoom / 1.1),
        '0' => return b.setZoom(1),
        else => {},
    };
    if (m.alt) switch (code) {
        keys.left => return b.goBack(),
        keys.right => return b.goForward(),
        else => return,
    };
    if (code == keys.f5) return b.reload();
    if (b.address_focused) return b.addressKey(code);
    if (m.ctrl) return;
    const page = b.viewHeight() * 0.9;
    switch (code) {
        keys.up => b.scrollBy(-50),
        keys.down => b.scrollBy(50),
        keys.page_up => b.scrollBy(-page),
        keys.page_down => b.scrollBy(page),
        keys.space => b.scrollBy(if (m.shift) -page else page),
        keys.home => b.scrollTo(0),
        keys.end => b.scrollTo(b.maxScroll()),
        keys.esc => b.stopLoading(),
        else => {},
    }
}

fn setZoom(b: *Browser, zoom: f32) void {
    // Keep the same part of the page at the top.
    const height = if (b.page) |p| p.tree.height else 0;
    const position = if (height > 0) b.scroll / height else 0;
    b.zoom = std.math.clamp(zoom, 0.3, 5);
    if (@abs(b.zoom - 1) < 0.04) b.zoom = 1;
    b.relayout() catch {
        b.needs_layout = true;
        return;
    };
    if (b.page) |p| b.scrollTo(position * p.tree.height);
}

fn addressKey(b: *Browser, code: u32) !void {
    b.needs_paint = true;
    switch (code) {
        keys.enter, keys.keypad_enter => {
            b.address_focused = false;
            b.address.all_selected = false;
            if (std.mem.trim(u8, b.address.text.items, " ").len == 0) return;
            var scratch: std.heap.ArenaAllocator = .init(b.gpa);
            defer scratch.deinit();
            try b.navigate(try net.fromUserInput(scratch.allocator(), b.io, b.address.text.items), .push);
        },
        keys.esc => {
            b.address_focused = false;
            b.address.all_selected = false;
            if (b.history.items.len > 0) try b.address.set(b.gpa, b.history.items[b.history_index].url);
        },
        keys.backspace => b.address.erase(.backward),
        keys.delete => b.address.erase(.forward),
        keys.left => b.address.move(.backward),
        keys.right => b.address.move(.forward),
        keys.home => b.address.moveTo(0),
        keys.end => b.address.moveTo(b.address.text.items.len),
        else => if (!b.modifiers.ctrl) if (keys.character(code, b.modifiers.shift)) |c| try b.address.insert(b.gpa, c),
    }
}

/// Single-line text being edited. The cursor always sits on a UTF-8 boundary.
const TextField = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    all_selected: bool = false,

    const Direction = enum { backward, forward };

    fn set(f: *TextField, gpa: Allocator, text: []const u8) !void {
        // `text` may be the field's own contents.
        const copy = try gpa.dupe(u8, text);
        f.text.deinit(gpa);
        f.text = .fromOwnedSlice(copy);
        f.cursor = text.len;
    }

    fn insert(f: *TextField, gpa: Allocator, c: u8) !void {
        if (f.all_selected) f.clear();
        try f.text.insert(gpa, f.cursor, c);
        f.cursor += 1;
    }

    fn clear(f: *TextField) void {
        f.text.clearRetainingCapacity();
        f.cursor = 0;
        f.all_selected = false;
    }

    fn neighbour(f: *TextField, direction: Direction) usize {
        const t = f.text.items;
        var i = f.cursor;
        switch (direction) {
            .backward => {
                if (i > 0) i -= 1;
                while (i > 0 and t[i] & 0xC0 == 0x80) i -= 1;
            },
            .forward => {
                if (i < t.len) i += 1;
                while (i < t.len and t[i] & 0xC0 == 0x80) i += 1;
            },
        }
        return i;
    }

    fn erase(f: *TextField, direction: Direction) void {
        if (f.all_selected) return f.clear();
        const other = f.neighbour(direction);
        const start = @min(f.cursor, other);
        f.text.replaceRangeAssumeCapacity(start, @max(f.cursor, other) - start, &.{});
        f.cursor = start;
    }

    fn move(f: *TextField, direction: Direction) void {
        if (f.all_selected) return f.moveTo(if (direction == .backward) 0 else f.text.items.len);
        f.cursor = f.neighbour(direction);
    }

    fn moveTo(f: *TextField, position: usize) void {
        f.cursor = position;
        f.all_selected = false;
    }
};

// --- Painting ---

fn paint(b: *Browser, buffer: *wayland.Buffer) !void {
    var canvas: Canvas = .init(buffer.pixels(), buffer.width, buffer.height);
    const everything = canvas.clip;
    const ui: Ui = .{ .canvas = &canvas, .lib = b.lib, .scale = @floatFromInt(b.window.scale) };
    const width: f32 = @floatFromInt(b.window.width);
    const height: f32 = @floatFromInt(b.window.height);

    canvas.clip = ui.rect(0, toolbar_height, width, height - toolbar_height).intersect(everything);
    if (b.page) |page| {
        const scale = ui.scale * b.zoom;
        var painter: Painter = .{
            .canvas = &canvas,
            .lib = b.lib,
            .scale = scale,
            // Whole-pixel scrolling keeps text identical between frames.
            .y = @round(toolbar_height * ui.scale - b.scroll * scale),
        };
        try painter.document(page.tree);
    } else canvas.fill(canvas.clip, .white);

    if (b.thumb()) |bar| {
        ui.fill(width - scrollbar_width, toolbar_height, scrollbar_width, height, .rgb(0xf0f0f0));
        ui.fill(width - scrollbar_width + 2, bar[0], scrollbar_width - 4, bar[1], .rgb(0xa0a0a0));
    }
    const status = if (b.hovered_link) |l| l else if (b.loading != null) "Loading\u{2026}" else "";
    if (status.len > 0) {
        const text_width = @min(try ui.textWidth(status), width * 0.7);
        ui.fill(0, height - 22, text_width + 16, 22, .rgb(0xe4e4e4));
        canvas.clip = ui.rect(0, height - 22, text_width + 8, 22).intersect(everything);
        try ui.text(8, height - 7, status, .rgb(0x333333));
    }

    canvas.clip = everything;
    ui.fill(0, 0, width, toolbar_height, .rgb(0xe8e8e8));
    ui.fill(0, toolbar_height - 1, width, 1, .rgb(0xbbbbbb));
    const enabled: Color = .rgb(0x333333);
    const disabled: Color = .rgb(0xb0b0b0);
    try ui.icon(0, "\u{2190}", if (b.history_index > 0) enabled else disabled);
    try ui.icon(1, "\u{2192}", if (b.history_index + 1 < b.history.items.len) enabled else disabled);
    try ui.icon(2, if (b.loading != null) "\u{2715}" else "\u{21bb}", enabled);
    try b.paintAddress(ui, 3 * button_width + 4, width - 3 * button_width - 12);
}

fn paintAddress(b: *Browser, ui: Ui, x: f32, width: f32) !void {
    if (width < 30) return;
    const y = 6;
    const height = toolbar_height - 13;
    ui.fill(x, y, width, height, if (b.address_focused) .rgb(0x4a80d0) else .rgb(0xb8b8b8));
    ui.fill(x + 1, y + 1, width - 2, height - 2, .white);
    const saved = ui.canvas.clip;
    defer ui.canvas.clip = saved;
    ui.canvas.clip = ui.rect(x + 1, y + 1, width - 2, height - 2).intersect(saved);

    const text = b.address.text.items;
    const caret = try ui.textWidth(text[0..b.address.cursor]);
    // Shift long text so that the caret stays visible while editing.
    const shift = if (b.address_focused) @max(0, caret - (width - 20)) else 0;
    const left = x + 8 - shift;
    if (b.address_focused and b.address.all_selected) {
        ui.fill(left, y + 4, try ui.textWidth(text), height - 8, .rgb(0xb5d2ff));
    }
    try ui.text(left, y + 18, text, .rgb(0x222222));
    if (b.address_focused and !b.address.all_selected) ui.fill(left + caret, y + 4, 1, height - 8, .black);
}

/// Drawing helpers for the browser's own controls, in window coordinates.
const Ui = struct {
    canvas: *Canvas,
    lib: *Library,
    scale: f32,

    fn rect(ui: Ui, x: f32, y: f32, w: f32, h: f32) Canvas.Rect {
        return .{
            .left = Canvas.snap(x * ui.scale),
            .top = Canvas.snap(y * ui.scale),
            .right = Canvas.snap((x + w) * ui.scale),
            .bottom = Canvas.snap((y + h) * ui.scale),
        };
    }

    fn fill(ui: Ui, x: f32, y: f32, w: f32, h: f32, color: Color) void {
        ui.canvas.fill(ui.rect(x, y, w, h), color);
    }

    fn style(ui: Ui, size: f32) !Library.TextStyle {
        const face = try ui.lib.select(.{ .families = "sans-serif", .weight = 400, .italic = false });
        return .{ .face = face, .size = size * ui.scale };
    }

    fn textWidth(ui: Ui, string: []const u8) !f32 {
        return try ui.lib.textWidth(try ui.style(14), string) / ui.scale;
    }

    fn text(ui: Ui, x: f32, baseline: f32, string: []const u8, color: Color) !void {
        try ui.canvas.drawText(ui.lib, try ui.style(14), x * ui.scale, baseline * ui.scale, string, color);
    }

    fn icon(ui: Ui, index: f32, string: []const u8, color: Color) !void {
        const s = try ui.style(20);
        const width = try ui.lib.textWidth(s, string) / ui.scale;
        const x = index * button_width + (button_width - width) / 2;
        try ui.canvas.drawText(ui.lib, s, x * ui.scale, 27 * ui.scale, string, color);
    }
};

test TextField {
    const gpa = std.testing.allocator;
    var f: TextField = .{};
    defer f.text.deinit(gpa);
    try f.set(gpa, "a\u{e9}b");
    f.move(.backward);
    f.erase(.backward);
    try std.testing.expectEqualStrings("ab", f.text.items);
    try f.insert(gpa, 'x');
    f.moveTo(0);
    f.erase(.forward);
    f.erase(.backward);
    try std.testing.expectEqualStrings("xb", f.text.items);
    f.all_selected = true;
    try f.insert(gpa, 'z');
    try std.testing.expectEqualStrings("z", f.text.items);
}
