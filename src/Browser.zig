const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const Canvas = @import("Canvas.zig");
const Color = @import("css/color.zig").Color;
const Library = @import("font/Library.zig");
const Profile = @import("Profile.zig");
const Page = @import("Page.zig");
const css = @import("css/style.zig");
const dom = @import("dom.zig");
const Painter = @import("paint.zig").Painter;
const keys = @import("keys.zig");
const net = @import("net.zig");
const wayland = @import("wayland.zig");
const Player = @import("media/Player.zig");
const Engine = @import("web/Engine.zig");
const Input = @import("web/input.zig");
const forms = @import("web/forms.zig");
const geometry = @import("web/geometry.zig");

const Browser = @This();

gpa: Allocator,
io: Io,
lib: *Library,
window: *wayland.Window,
wake: posix.fd_t,
engine: *Engine,
input: Input,

next: ?struct { page: *Page, navigation: Navigation } = null,
history: std.ArrayList(HistoryEntry) = .empty,
history_index: usize = 0,
restore: ?[2]f32 = null,
title: std.ArrayList(u8) = .empty,
shown_url: []const u8 = "",

zoom: f32 = 1,
needs_paint: bool = true,
content: u32 = 0,
video_area: Canvas.Rect = .empty,
quit: bool = false,
save_cookies_at: f64 = 0,

address: TextField = .{},
address_focused: bool = false,
mouse: ?[2]f32 = null,
mouse_down: ?Target = null,
drag_offset: f32 = 0,
hovered_link: std.ArrayList(u8) = .empty,
menu_shown: ?*dom.Node = null,
modifiers: wayland.Modifiers = .{},
repeat_rate: u32 = 25,
repeat_delay_ms: u32 = 400,
repeat: ?struct { code: u32, at_ms: i64 } = null,

const toolbar_height = 40;
const scrollbar_width = 12;
const menu_row = 22;

const HistoryEntry = struct { url: []const u8, scroll: [2]f32 = .{ 0, 0 } };

const Navigation = union(enum) {
    push,
    replace,
    traverse: usize,
};

const Target = enum { address, scrollbar, content, menu };

pub fn run(gpa: Allocator, io: Io, client: *net.Pool, lib: *Library, window: *wayland.Window, sound: ?*const Player.Sound, profile: Profile, url: []const u8) !void {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    const wake: posix.fd_t = @intCast(rc);
    defer _ = linux.close(wake);
    const engine = try Engine.create(gpa, io, client, lib, wake);
    defer engine.destroy();
    engine.sound = sound;
    profile.open(engine);
    defer Profile.save(engine);
    var b: Browser = .{ .gpa = gpa, .io = io, .lib = lib, .window = window, .wake = wake, .engine = engine, .input = .{ .engine = engine } };
    defer b.deinit();
    try b.navigate(.{ .url = url }, .push);
    while (!b.quit) {
        try b.step();
        if (engine.now() < b.save_cookies_at) continue;
        b.save_cookies_at = engine.now() + 3000;
        Profile.save(engine);
    }
}

fn deinit(b: *Browser) void {
    for (b.history.items) |h| b.gpa.free(h.url);
    b.history.deinit(b.gpa);
    b.address.text.deinit(b.gpa);
    b.hovered_link.deinit(b.gpa);
    b.title.deinit(b.gpa);
    b.input.deinit();
}

fn step(b: *Browser) !void {
    b.engine.pixel_ratio = b.scale();
    try b.engine.turn();
    try b.follow();
    if (b.current()) |page| if (page.needs_paint and page.loader.canRender()) {
        b.needs_paint = true;
    };
    const has_new_frame = if (b.current()) |page| page.has_new_frame else false;
    if (b.needs_paint or has_new_frame) if (try b.window.acquire()) |buffer| {
        if (b.needs_paint) b.content +%= 1;
        const everything: Canvas.Rect = .{ .left = 0, .top = 0, .right = @intCast(buffer.width), .bottom = @intCast(buffer.height) };
        const area = if (buffer.content == b.content) b.video_area else everything;
        b.needs_paint = false;
        if (b.current()) |page| page.has_new_frame = false;
        if (!area.isEmpty()) {
            try b.paint(buffer, area);
            buffer.content = b.content;
            try b.window.present(buffer, area);
        }
    };
    try b.window.flush();

    var fds = [_]posix.pollfd{
        .{ .fd = b.window.handle(), .events = posix.POLL.IN },
        .{ .fd = b.wake, .events = posix.POLL.IN },
    };
    var wait: f64 = b.engine.timeout() orelse 10_000;
    if (b.repeat) |r| wait = @min(wait, @as(f64, @floatFromInt(r.at_ms - b.now())));
    _ = try posix.poll(&fds, @ceil(std.math.clamp(wait, 0, 10_000)));

    if (fds[1].revents != 0) {
        var count: u64 = 0;
        _ = linux.read(b.wake, std.mem.asBytes(&count), 8);
    }
    if (fds[0].revents != 0) {
        try b.window.receive();
        var i: usize = 0;
        const list = &b.window.events;
        while (i < list.items.len) : (i += 1) {
            if (list.items[i] == .pointer_move and i + 1 < list.items.len and list.items[i + 1] == .pointer_move) continue;
            try b.handle(list.items[i]);
        }
        list.clearRetainingCapacity();
    }
    if (b.repeat) |r| if (b.now() >= r.at_ms) {
        b.repeat = .{ .code = r.code, .at_ms = b.now() + @divTrunc(1000, @max(1, b.repeat_rate)) };
        try b.keyPressed(r.code, true);
    };
}

fn now(b: *Browser) i64 {
    return Io.Clock.awake.now(b.io).toMilliseconds();
}

fn scale(b: *const Browser) f32 {
    return @as(f32, @floatFromInt(b.window.scale)) * b.zoom;
}

fn current(b: *Browser) ?*Page {
    const page = b.engine.top orelse return null;
    return if (page.loader.phase == .waiting) null else page;
}

fn handle(b: *Browser, event: wayland.Event) !void {
    switch (event) {
        .resize => try b.resized(),
        .frame => {},
        .close => b.quit = true,
        .pointer_move => |p| try b.pointerMoved(.{ p.x, p.y }),
        .pointer_leave => {
            b.mouse = null;
            try b.input.leave();
            try b.updateHover();
        },
        .button => |button| try b.buttonEvent(button.code, button.pressed),
        .scroll => |distance| {
            try b.input.wheel(0, distance / b.zoom);
            if (b.mouse) |p| if (b.targetAt(p) == .content) try b.input.move(p[0] / b.zoom, (p[1] - toolbar_height) / b.zoom);
        },
        .key => |key| {
            if (key.pressed) {
                b.repeat = if (b.repeat_rate > 0) .{ .code = key.code, .at_ms = b.now() + b.repeat_delay_ms } else null;
                try b.keyPressed(key.code, false);
            } else {
                if (b.repeat) |r| if (r.code == key.code) {
                    b.repeat = null;
                };
                if (!b.address_focused) _ = try b.input.key(key.code, false, false);
            }
        },
        .modifiers => |m| {
            b.modifiers = m;
            b.input.modifiers = .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt };
        },
        .keyboard_leave => b.repeat = null,
        .repeat_info => |info| {
            b.repeat_rate = info.rate;
            b.repeat_delay_ms = info.delay_ms;
        },
    }
}

fn resized(b: *Browser) !void {
    b.needs_paint = true;
    b.engine.pixel_ratio = b.scale();
    if (b.engine.top) |page| try page.setViewport(b.viewport());
    if (b.next) |n| try n.page.setViewport(b.viewport());
}

fn navigate(b: *Browser, to: Engine.Destination, navigation: Navigation) !void {
    b.stopLoading();
    const page = try b.engine.prepare(to, b.viewport());
    b.next = .{ .page = page, .navigation = navigation };
    if (!b.address_focused) try b.address.set(b.gpa, to.url);
    b.needs_paint = true;
}

fn stopLoading(b: *Browser) void {
    const n = b.next orelse return;
    b.next = null;
    n.page.detach();
    b.needs_paint = true;
}

fn follow(b: *Browser) !void {
    if (b.engine.navigation) |wanted| {
        b.engine.navigation = null;
        switch (wanted) {
            .push => |to| try b.navigate(to, .push),
            .replace => |to| try b.navigate(to, .replace),
            .reload => try b.reload(.no_cache),
            .traverse => |delta| try b.travel(delta),
        }
    }
    if (b.next) |n| if (n.page.loader.phase != .waiting) {
        b.next = null;
        b.saveScroll();
        b.engine.show(n.page);
        b.restore = null;
        switch (n.navigation) {
            .push => {
                const keep = if (b.history.items.len == 0) 0 else b.history_index + 1;
                for (b.history.items[keep..]) |h| b.gpa.free(h.url);
                b.history.shrinkRetainingCapacity(keep);
                try b.history.append(b.gpa, .{ .url = try b.gpa.dupe(u8, n.page.url) });
                b.history_index = keep;
            },
            .replace => {},
            .traverse => |index| {
                b.history_index = index;
                b.restore = b.history.items[index].scroll;
            },
        }
        b.shown_url = "";
        b.needs_paint = true;
        if (b.mouse) |p| try b.pointerMoved(p);
    };
    const page = b.current() orelse return;
    if (b.shown_url.ptr != page.url.ptr) {
        b.shown_url = page.url;
        const entry = &b.history.items[b.history_index];
        const copy = try b.gpa.dupe(u8, page.url);
        b.gpa.free(entry.url);
        entry.url = copy;
        if (!b.address_focused and b.next == null) try b.address.set(b.gpa, page.url);
        b.needs_paint = true;
    }
    if (!std.mem.eql(u8, b.title.items, page.title)) {
        b.title.clearRetainingCapacity();
        try b.title.appendSlice(b.gpa, page.title);
        try b.window.setTitle(page.title);
    }
    if (b.restore) |to| if (page.loader.phase == .complete) {
        b.restore = null;
        if (page.scroll[1] == 0) try page.scrollTo(to[0], to[1]);
    };
}

fn saveScroll(b: *Browser) void {
    const page = b.engine.top orelse return;
    if (b.history_index < b.history.items.len) b.history.items[b.history_index].scroll = page.scroll;
}

fn canTravel(b: *Browser, delta: i32) bool {
    if (b.engine.top) |page| {
        const inner = @as(i64, @intCast(page.entry)) + delta;
        if (inner >= 0 and inner < page.entries.items.len) return true;
    }
    const outer = @as(i64, @intCast(b.history_index)) + delta;
    return outer >= 0 and outer < b.history.items.len;
}

fn go(b: *Browser, delta: i32) !void {
    if (!b.canTravel(delta)) return;
    if (b.current()) |page| {
        try page.traverse(delta);
        b.needs_paint = true;
    } else try b.travel(delta);
}

fn travel(b: *Browser, delta: i32) !void {
    const outer = @as(i64, @intCast(b.history_index)) + delta;
    if (outer < 0 or outer >= b.history.items.len) return;
    const index: usize = @intCast(outer);
    try b.navigate(.{ .url = b.history.items[index].url, .cache = .force_cache }, .{ .traverse = index });
}

fn reload(b: *Browser, cache: net.Cache.Mode) !void {
    b.saveScroll();
    if (b.history.items.len > 0) try b.navigate(.{ .url = b.history.items[b.history_index].url, .cache = cache }, .{ .traverse = b.history_index });
}

fn viewport(b: *Browser) css.Viewport {
    return .{
        .width = @max(1, (@as(f32, @floatFromInt(b.window.width)) - scrollbar_width) / b.zoom),
        .height = b.viewHeight(),
    };
}

fn viewHeight(b: *Browser) f32 {
    return @max(1, (@as(f32, @floatFromInt(b.window.height)) - toolbar_height) / b.zoom);
}

fn maxScroll(b: *Browser) f32 {
    const page = b.current() orelse return 0;
    return @max(0, page.tree.height - b.viewHeight());
}

fn thumb(b: *Browser) ?[2]f32 {
    const max = b.maxScroll();
    if (max <= 0) return null;
    const track = @as(f32, @floatFromInt(b.window.height)) - toolbar_height;
    const length = @max(24, track * b.viewHeight() / (max + b.viewHeight()));
    return .{ toolbar_height + (track - length) * @min(1, b.engine.top.?.scroll[1] / max), length };
}

fn targetAt(b: *Browser, p: [2]f32) Target {
    const x, const y = p;
    if (b.menu_shown != null) if (b.menuArea() catch null) |m| {
        if (x >= m.x and x < m.x + m.width and y >= m.y and y < m.y + m.height) return .menu;
    };
    if (y < toolbar_height) return .address;
    if (x >= @as(f32, @floatFromInt(b.window.width)) - scrollbar_width) return .scrollbar;
    return .content;
}

fn pointerMoved(b: *Browser, p: [2]f32) !void {
    b.mouse = p;
    if (b.mouse_down == .scrollbar) {
        if (b.thumb()) |bar| {
            const track = @as(f32, @floatFromInt(b.window.height)) - toolbar_height - bar[1];
            if (track > 0) try b.engine.top.?.scrollTo(null, (p[1] - b.drag_offset - toolbar_height) / track * b.maxScroll());
        }
        return;
    }
    if (b.menu_shown != null) b.needs_paint = true;
    if (b.mouse_down == .content or b.targetAt(p) == .content) {
        try b.input.move(p[0] / b.zoom, (p[1] - toolbar_height) / b.zoom);
    } else if (b.mouse_down == null) try b.input.leave();
    try b.updateHover();
}

fn updateHover(b: *Browser) !void {
    const target = if (b.mouse) |p| b.targetAt(p) else .scrollbar;
    try b.window.setCursor(switch (target) {
        .address => .text,
        .content => switch (try b.input.cursor()) {
            .default => .default,
            .pointer => .pointer,
            .text => .text,
        },
        else => .default,
    });
    const link = if (target == .content) (try b.input.hoveredLink(b.engine.scratch.allocator())) orelse "" else "";
    if (std.mem.eql(u8, link, b.hovered_link.items)) return;
    b.hovered_link.clearRetainingCapacity();
    try b.hovered_link.appendSlice(b.gpa, link);
    b.needs_paint = true;
}

fn buttonEvent(b: *Browser, code: u32, pressed: bool) !void {
    if (code == keys.button_back) return if (pressed) b.go(-1);
    if (code == keys.button_forward) return if (pressed) b.go(1);
    const p = b.mouse orelse return;
    const target = b.targetAt(p);
    const button: Input.Button = switch (code) {
        keys.button_left => .left,
        keys.button_right => .right,
        keys.button_middle => .middle,
        else => return,
    };
    const down = b.mouse_down;
    b.mouse_down = if (pressed) target else null;
    if (pressed and target == .menu) return b.chooseAt(p);
    if (pressed and button == .left) {
        b.input.menu = null;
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
    }
    if (pressed) {
        if (target == .content) try b.input.press(button);
        return;
    }
    if (down == .content) {
        try b.input.release(button);
        try b.updateHover();
    }
}

const Area = struct { x: f32, y: f32, width: f32, height: f32, first: usize, count: usize };

fn menuArea(b: *Browser) !?Area {
    const select = b.input.menu orelse return null;
    if (!select.isConnected()) return null;
    const page: *Page = @ptrCast(@alignCast(select.document.page orelse return null));
    if (page.detached) return null;
    const r = (try geometry.rectOf(page, select)) orelse return null;
    const at = try Input.outside(page, r.x, r.y);
    const list = try Input.options(b.engine.scratch.allocator(), select);
    const bottom: f32 = @floatFromInt(b.window.height);
    const y = toolbar_height + (at[1] + r.height) * b.zoom;
    const room: usize = @trunc(@max(3, (bottom - y - 4) / menu_row));
    const count = @min(list.len, room);
    const selected = forms.selectedOption(select);
    var first: usize = 0;
    for (list, 0..) |n, i| if (n == selected and i >= count) {
        first = i + 1 - count;
    };
    return .{ .x = at[0] * b.zoom, .y = y, .width = @max(80, r.width * b.zoom), .height = @as(f32, @floatFromInt(count)) * menu_row + 2, .first = first, .count = count };
}

fn chooseAt(b: *Browser, p: [2]f32) !void {
    const area = (try b.menuArea()) orelse return;
    const list = try Input.options(b.engine.scratch.allocator(), b.input.menu.?);
    const row: usize = @trunc(@max(0, (p[1] - area.y - 1) / menu_row));
    if (row < area.count) try b.input.choose(list[area.first + row]);
    b.needs_paint = true;
}

fn keyPressed(b: *Browser, code: u32, repeat: bool) !void {
    const m = b.modifiers;
    if (m.ctrl) switch (keys.character(code, false) orelse 0) {
        'l' => {
            b.address_focused = true;
            b.address.all_selected = true;
            b.needs_paint = true;
            return;
        },
        'r' => return b.reload(if (m.shift) .reload else .no_cache),
        'q', 'w' => {
            b.quit = true;
            return;
        },
        '=', '+' => return b.setZoom(b.zoom * 1.1),
        '-' => return b.setZoom(b.zoom / 1.1),
        '0' => return b.setZoom(1),
        else => {},
    };
    if (m.alt and code == keys.left) return b.go(-1);
    if (m.alt and code == keys.right) return b.go(1);
    if (code == keys.f5) return b.reload(if (m.shift or m.ctrl) .reload else .no_cache);
    if (b.address_focused) return b.addressKey(code);
    if (code == keys.esc and b.next != null) b.stopLoading();
    if (m.ctrl and keys.character(code, false) == 'v') try b.input.setClipboard(try b.window.paste());
    _ = try b.input.key(code, true, repeat);
    if (b.input.copied) {
        b.input.copied = false;
        try b.window.copy(b.input.clipboard.items);
    }
}

fn setZoom(b: *Browser, zoom: f32) !void {
    const page = b.current();
    const height = if (page) |p| p.tree.height else 0;
    const position = if (height > 0) page.?.scroll[1] / height else 0;
    b.zoom = std.math.clamp(zoom, 0.3, 5);
    if (@abs(b.zoom - 1) < 0.04) b.zoom = 1;
    try b.resized();
    if (page) |p| {
        try p.ensureLayout();
        try p.scrollTo(null, position * p.tree.height);
    }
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
            const url = try net.fromUserInput(scratch.allocator(), b.io, b.address.text.items);
            const clean, const fragment = net.splitFragment(url);
            if (fragment != null) if (b.current()) |page| if (std.mem.eql(u8, clean, net.splitFragment(page.url)[0])) {
                return page.navigate(url, false);
            };
            try b.navigate(.{ .url = url }, .push);
        },
        keys.esc => {
            b.address_focused = false;
            b.address.all_selected = false;
            if (b.current()) |page| try b.address.set(b.gpa, page.url);
        },
        keys.backspace => b.address.erase(.backward),
        keys.delete => b.address.erase(.forward),
        keys.left => b.address.move(.backward),
        keys.right => b.address.move(.forward),
        keys.home => b.address.moveTo(0),
        keys.end => b.address.moveTo(b.address.text.items.len),
        else => {
            const c = keys.character(code, b.modifiers.shift and !b.modifiers.ctrl) orelse return;
            if (!b.modifiers.ctrl) return b.address.insert(b.gpa, &.{c});
            switch (c) {
                'a' => b.address.all_selected = b.address.text.items.len > 0,
                'c', 'x' => if (b.address.all_selected and b.address.text.items.len > 0) {
                    try b.window.copy(b.address.text.items);
                    if (c == 'x') b.address.clear();
                },
                'v' => {
                    const line = try singleLine(b.gpa, try b.window.paste());
                    defer b.gpa.free(line);
                    if (line.len > 0) try b.address.insert(b.gpa, line);
                },
                else => {},
            }
        },
    }
}

fn singleLine(gpa: Allocator, text: []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    var rest = std.mem.trim(u8, text, &std.ascii.whitespace);
    while (rest.len > 0) {
        const end = std.mem.findAny(u8, rest, &std.ascii.whitespace) orelse rest.len;
        for (rest[0..end]) |c| if (!std.ascii.isControl(c)) try line.append(gpa, c);
        const next = std.mem.findNonePos(u8, rest, end, &std.ascii.whitespace) orelse rest.len;
        if (next > end and std.mem.findAny(u8, rest[end..next], "\r\n") == null) try line.append(gpa, ' ');
        rest = rest[next..];
    }
    return line.toOwnedSlice(gpa);
}

const TextField = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    all_selected: bool = false,

    const Direction = enum { backward, forward };

    fn set(f: *TextField, gpa: Allocator, text: []const u8) !void {
        const copy = try gpa.dupe(u8, text);
        f.text.deinit(gpa);
        f.text = .fromOwnedSlice(copy);
        f.cursor = text.len;
    }

    fn insert(f: *TextField, gpa: Allocator, text: []const u8) !void {
        if (f.all_selected) f.clear();
        try f.text.insertSlice(gpa, f.cursor, text);
        f.cursor += text.len;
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

fn paint(b: *Browser, buffer: *wayland.Buffer, everything: Canvas.Rect) !void {
    var canvas: Canvas = .init(buffer.pixels(), buffer.width, buffer.height);
    b.video_area = .empty;
    const ui: Ui = .{ .canvas = &canvas, .lib = b.lib, .scale = @floatFromInt(b.window.scale) };
    const width: f32 = @floatFromInt(b.window.width);
    const height: f32 = @floatFromInt(b.window.height);

    canvas.clip = ui.rect(0, toolbar_height, width, height - toolbar_height).intersect(everything);
    if (b.current()) |page| {
        if (page.loader.canRender()) try page.ensureLayout();
        page.needs_paint = false;
        const factor = ui.scale * b.zoom;
        var painter: Painter = .{
            .canvas = &canvas,
            .lib = b.lib,
            .scale = factor,
            .x = @round(-page.scroll[0] * factor),
            .y = @round(toolbar_height * ui.scale - page.scroll[1] * factor),
            .scroll = page.scroll,
            .video_area = &b.video_area,
            .stage = b.engine.stage.begin(b.engine.now()),
        };
        try painter.document(page.tree);
        try painter.selection(page);
    } else canvas.fill(canvas.clip, .white);

    ui.fill(width - scrollbar_width, toolbar_height, scrollbar_width, height, .rgb(0xf0f0f0));
    if (b.thumb()) |bar| ui.fill(width - scrollbar_width + 2, bar[0], scrollbar_width - 4, bar[1], .rgb(0xa0a0a0));
    b.menu_shown = b.input.menu;
    try b.paintMenu(ui);
    try b.paintNotice(ui, width);
    canvas.clip = everything;
    const status = if (b.hovered_link.items.len > 0) b.hovered_link.items else if (b.next != null) "Loading\u{2026}" else "";
    if (status.len > 0) {
        const text_width = @min(try ui.textWidth(status), width * 0.7);
        ui.fill(0, height - 22, text_width + 16, 22, .rgb(0xe4e4e4));
        canvas.clip = ui.rect(0, height - 22, text_width + 8, 22).intersect(everything);
        try ui.text(8, height - 7, status, .rgb(0x333333));
    }

    canvas.clip = everything;
    ui.fill(0, 0, width, toolbar_height, .rgb(0xe8e8e8));
    ui.fill(0, toolbar_height - 1, width, 1, .rgb(0xbbbbbb));
    try b.paintAddress(ui, 8, width - 16);
}

fn paintNotice(b: *Browser, ui: Ui, width: f32) !void {
    const notice = b.engine.liveNotice() orelse return;
    const r = (try geometry.rectOf(notice.page, notice.node)) orelse return;
    const at = try Input.outside(notice.page, r.x, r.y + r.height);
    const text_width = @min(try ui.textWidth(notice.text), width - 40);
    const x = std.math.clamp(at[0] * b.zoom, 4, @max(4, width - text_width - 32));
    const y = @max(toolbar_height + 4, toolbar_height + at[1] * b.zoom + 6);
    ui.fill(x, y, text_width + 18, 28, .rgb(0x888888));
    ui.fill(x + 1, y + 1, text_width + 16, 26, .white);
    const saved = ui.canvas.clip;
    defer ui.canvas.clip = saved;
    ui.canvas.clip = ui.rect(x + 1, y + 1, text_width + 12, 26).intersect(saved);
    try ui.text(x + 9, y + 19, notice.text, .rgb(0x222222));
}

fn paintMenu(b: *Browser, ui: Ui) !void {
    const area = (try b.menuArea()) orelse return;
    const a = b.engine.scratch.allocator();
    const select = b.input.menu.?;
    const list = try Input.options(a, select);
    const selected = forms.selectedOption(select);
    ui.fill(area.x, area.y, area.width, area.height, .rgb(0x888888));
    ui.fill(area.x + 1, area.y + 1, area.width - 2, area.height - 2, .white);
    const saved = ui.canvas.clip;
    defer ui.canvas.clip = saved;
    ui.canvas.clip = ui.rect(area.x + 1, area.y + 1, area.width - 2, area.height - 2).intersect(saved);
    for (list[area.first..][0..area.count], 0..) |n, i| {
        const y = area.y + 1 + @as(f32, @floatFromInt(i)) * menu_row;
        const hovered = if (b.mouse) |p| p[0] >= area.x and p[0] < area.x + area.width and p[1] >= y and p[1] < y + menu_row else false;
        if (hovered or n == selected) ui.fill(area.x, y, area.width, menu_row, .rgb(if (hovered) 0xcfe2ff else 0xe8e8e8));
        var label: std.ArrayList(u8) = .empty;
        try n.appendTextContent(a, &label);
        try ui.text(area.x + 6, y + 16, std.mem.trim(u8, label.items, " \t\r\n"), .rgb(if (forms.isDisabled(n)) 0x999999 else 0x222222));
    }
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
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    const parts = try Library.Text.line(ui.lib, arena.allocator(), try ui.style(14), text, 0);
    const caret = try Library.Text.caretIn(ui.lib, parts, b.address.cursor) / ui.scale;
    const shift = if (b.address_focused) @max(0, caret - (width - 20)) else 0;
    const left = x + 8 - shift;
    if (b.address_focused and b.address.all_selected) {
        ui.fill(left, y + 4, try ui.textWidth(text), height - 8, .rgb(0xb5d2ff));
    }
    try ui.text(left, y + 18, text, .rgb(0x222222));
    if (b.address_focused and !b.address.all_selected) ui.fill(left + caret, y + 4, 1, height - 8, .black);
}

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
        var arena: std.heap.ArenaAllocator = .init(ui.lib.gpa);
        defer arena.deinit();
        return Library.Text.widthOf(try Library.Text.line(ui.lib, arena.allocator(), try ui.style(14), string, null)) / ui.scale;
    }

    fn text(ui: Ui, x: f32, baseline: f32, string: []const u8, color: Color) !void {
        var arena: std.heap.ArenaAllocator = .init(ui.lib.gpa);
        defer arena.deinit();
        for (try Library.Text.line(ui.lib, arena.allocator(), try ui.style(14), string, null)) |p| {
            try ui.canvas.drawText(ui.lib, p.style, x * ui.scale + p.x, baseline * ui.scale, p.text, color);
        }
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
    try f.insert(gpa, "x");
    f.moveTo(0);
    f.erase(.forward);
    f.erase(.backward);
    try std.testing.expectEqualStrings("xb", f.text.items);
    f.all_selected = true;
    try f.insert(gpa, "z\u{e9}");
    try f.insert(gpa, "y");
    try std.testing.expectEqualStrings("z\u{e9}y", f.text.items);
}

test singleLine {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ " https://ziglang.org/\n", "https://ziglang.org/" },
        .{ "https://ziglang.org/\r\n  learn/", "https://ziglang.org/learn/" },
        .{ "two \t words\x00", "two words" },
        .{ " \n", "" },
    }) |case| {
        const line = try singleLine(gpa, case[0]);
        defer gpa.free(line);
        try std.testing.expectEqualStrings(case[1], line);
    }
}
