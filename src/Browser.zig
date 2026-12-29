const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const Canvas = @import("Canvas.zig");
const Library = @import("font/Library.zig");
const Profile = @import("Profile.zig");
const Page = @import("Page.zig");
const css = @import("css/style.zig");
const dom = @import("dom.zig");
const paint_mod = @import("paint.zig");
const Painter = paint_mod.Painter;
const keys = @import("keys.zig");
const net = @import("net.zig");
const wayland = @import("wayland.zig");
const Player = @import("media/Player.zig");
const Tab = @import("Tab.zig");
const TabStrip = @import("TabStrip.zig");
const Ui = @import("Ui.zig");
const Engine = @import("web/Engine.zig");
const Input = @import("web/input.zig");
const contexts = @import("web/tabs.zig");
const forms = @import("web/forms.zig");
const geometry = @import("web/geometry.zig");
const site_data = @import("web/site_data.zig");

const Browser = @This();

gpa: Allocator,
io: Io,
lib: *Library,
window: *wayland.Window,
wake: posix.fd_t,
engine: *Engine,

tabs: std.ArrayList(*Tab) = .empty,
active: usize = 0,
closed: std.ArrayList(Tab.Closed) = .empty,
strip: TabStrip = .{},
collect_at: ?i64 = null,

title: std.ArrayList(u8) = .empty,
needs_paint: bool = true,
content: u32 = 0,
top_content: u32 = 1,
chrome_content: u32 = 1,
last_thumb: ?[2]f32 = null,
frame_record: ?paint_mod.FrameRecord = null,
video_area: Canvas.Rect = .empty,
quit: bool = false,
save_cookies_at: f64 = 0,

mouse: ?[2]f32 = null,
mouse_down: ?Target = null,
drag_offset: f32 = 0,
hovered_link: std.ArrayList(u8) = .empty,
menu_shown: ?*dom.Node = null,
modifiers: wayland.Modifiers = .{},
repeat_rate: u32 = 25,
repeat_delay_ms: u32 = 400,
repeat: ?struct { code: u32, at_ms: i64 } = null,

pub const toolbar_height = 40;
pub const chrome_height = TabStrip.height + toolbar_height;
const scrollbar_width = 12;
const menu_row = 22;
const bar_height = 36;
const max_closed = 25;

const Target = enum { strip, address, scrollbar, content, menu, bar };

pub fn run(gpa: Allocator, io: Io, client: *net.Pool, lib: *Library, window: *wayland.Window, sound: ?*const Player.Sound, profile: Profile, urls: []const []const u8) !void {
    const wake = try newWake();
    defer _ = linux.close(wake);
    const engine = try Engine.create(gpa, io, client, lib, wake);
    defer engine.destroy();
    engine.sound = sound;
    profile.open(engine);
    defer Profile.save(engine);
    var b: Browser = .init(engine, window);
    defer b.deinit();
    for (urls) |url| try b.openUrl(url);
    while (!b.quit) {
        try b.step();
        if (engine.now() < b.save_cookies_at) continue;
        b.save_cookies_at = engine.now() + 3000;
        Profile.save(engine);
    }
}

pub fn newWake() !posix.fd_t {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else error.SystemResources;
}

pub fn init(engine: *Engine, window: *wayland.Window) Browser {
    return .{ .gpa = engine.gpa, .io = engine.io, .lib = engine.lib, .window = window, .wake = engine.wake.?, .engine = engine };
}

pub fn deinit(b: *Browser) void {
    for (b.tabs.items) |t| t.destroy();
    b.tabs.deinit(b.gpa);
    for (b.closed.items) |*c| c.deinit(b.gpa);
    b.closed.deinit(b.gpa);
    b.hovered_link.deinit(b.gpa);
    b.title.deinit(b.gpa);
}

pub fn current(b: *const Browser) ?*Tab {
    return if (b.active < b.tabs.items.len) b.tabs.items[b.active] else null;
}

fn page(b: *const Browser) ?*Page {
    return (b.current() orelse return null).page();
}

pub fn openUrl(b: *Browser, url: []const u8) !void {
    const t = try b.addTab(b.tabs.items.len) orelse return;
    try t.navigate(.{ .url = url }, .push);
    if (b.tabs.items.len == 1) try b.activate(0);
}

fn addTab(b: *Browser, at: usize) !?*Tab {
    if (b.engine.tabs.list.items.len >= contexts.max_tabs) return null;
    const core = try contexts.create(b.engine, b.viewport(1), b.scale(1));
    core.is_new = false;
    return try b.insert(core, at);
}

fn insert(b: *Browser, core: *contexts.Tab, at: usize) !*Tab {
    const t = Tab.create(b.gpa, b.engine, core) catch |err| {
        contexts.close(b.engine, core);
        return err;
    };
    errdefer t.destroy();
    try b.tabs.insert(b.gpa, at, t);
    if (b.tabs.items.len > 1 and at <= b.active) b.active += 1;
    b.needs_paint = true;
    b.sizeStrip();
    return t;
}

fn newTab(b: *Browser) !void {
    const t = try b.addTab(b.tabs.items.len) orelse return;
    t.address_focused = true;
    try t.navigate(.{ .url = "about:home" }, .push);
    try b.activate(b.tabs.items.len - 1);
}

fn reopenTab(b: *Browser) !void {
    if (b.closed.items.len == 0) return;
    const t = try b.addTab(b.tabs.items.len) orelse return;
    const c = b.closed.pop().?;
    t.history = c.history;
    t.history_index = c.index;
    t.core.history_length = c.history.items.len;
    t.zoom = c.zoom;
    b.size(t);
    try t.travelTo(c.index);
    try b.activate(b.tabs.items.len - 1);
}

pub fn closeTab(b: *Browser, i: usize) !void {
    const t = b.tabs.items[i];
    try b.closed.ensureUnusedCapacity(b.gpa, 1);
    if (t.takeHistory()) |c| {
        if (b.closed.items.len == max_closed) {
            var oldest = b.closed.orderedRemove(0);
            oldest.deinit(b.gpa);
        }
        b.closed.appendAssumeCapacity(c);
    }
    const was_active = i == b.active;
    const next = b.successorOf(i);
    if (was_active) {
        b.engine.capture.forget();
        b.mouse_down = null;
    }
    _ = b.tabs.orderedRemove(i);
    t.destroy();
    b.collect_at = b.now() + 1000;
    b.needs_paint = true;
    b.sizeStrip();
    if (b.tabs.items.len == 0) {
        b.quit = true;
        return;
    }
    if (was_active) return b.show(if (next > i) next - 1 else next);
    if (i < b.active) b.active -= 1;
}

fn successorOf(b: *const Browser, i: usize) usize {
    const list = b.tabs.items;
    const parent = list[i].core.placed_by;
    if (parent != 0) {
        if (i + 1 < list.len and list[i + 1].core.placed_by == parent) return i + 1;
        for (list, 0..) |t, n| if (t.core.id == parent) return n;
    }
    return if (i + 1 < list.len) i + 1 else i -| 1;
}

pub fn activate(b: *Browser, i: usize) !void {
    if (b.current()) |t| if (t.core.is_visible) {
        if (i == b.active) return;
        try t.input.pause();
    };
    try b.show(i);
}

fn show(b: *Browser, i: usize) !void {
    const t = b.tabs.items[i];
    b.active = i;
    b.mouse_down = null;
    b.needs_paint = true;
    try contexts.activate(b.engine, t.core);
    b.size(t);
    if (t.core.page) |p| try p.setViewport(t.core.viewport);
    t.input.modifiers = .{ .shift = b.modifiers.shift, .ctrl = b.modifiers.ctrl, .alt = b.modifiers.alt };
    try t.input.unpause();
    b.strip.reveal(i);
    if (b.mouse) |p| try b.pointerMoved(p) else try b.updateHover();
}

fn cycle(b: *Browser, forward: bool) !void {
    const n = b.tabs.items.len;
    if (n > 1) try b.activate((b.active + if (forward) 1 else n - 1) % n);
}

fn sizeStrip(b: *Browser) void {
    b.strip.width = @floatFromInt(b.window.width);
    b.strip.count = b.tabs.items.len;
    b.strip.scroll(0);
    b.strip.hovered = .none;
    b.strip.pressed = .none;
}

pub fn step(b: *Browser) !void {
    try b.engine.turn();
    try b.follow();
    if (b.quit) return;
    const page_dirty = if (b.page()) |p| p.needs_paint and p.loader.canRender() else false;
    const has_new_frame = if (b.page()) |p| p.has_new_frame else false;
    if (b.needs_paint or page_dirty or has_new_frame) if (try b.window.acquire()) |buffer| {
        const everything: Canvas.Rect = .{ .left = 0, .top = 0, .right = @intCast(buffer.width), .bottom = @intCast(buffer.height) };
        const thumb_now = b.thumb();
        const thumb_changed = !std.meta.eql(thumb_now, b.last_thumb);
        const status_shown = b.hovered_link.items.len > 0 or (if (b.current()) |t| t.core.next != null else false);
        const has_overlay = b.menu_shown != null or b.engine.liveNotice() != null or (if (b.current()) |t| t.input.menu != null or t.clearing != .no else false);
        const is_frame_only = !b.needs_paint and page_dirty and !has_overlay and !status_shown and !thumb_changed and
            (if (b.page()) |p| p.frame_only and p.dirty_frame != null else false);
        if (b.needs_paint or thumb_changed or status_shown or has_overlay) {
            b.chrome_content +%= 1;
            b.last_thumb = thumb_now;
        }
        if (b.needs_paint or (page_dirty and !is_frame_only)) {
            b.top_content +%= 1;
            b.frame_record = null;
        }
        if (b.needs_paint or page_dirty) b.content +%= 1;
        const fast_iframe = is_frame_only and
            buffer.top_content == b.top_content and
            buffer.chrome_content == b.chrome_content and
            (if (b.frame_record) |rec| rec.page == b.page().?.dirty_frame.? else false);
        const area = if (fast_iframe)
            b.frame_record.?.clip.intersect(everything)
        else if (buffer.content == b.content)
            b.video_area
        else
            everything;
        b.needs_paint = false;
        if (b.page()) |p| {
            p.has_new_frame = false;
            p.needs_paint = false;
            p.frame_only = false;
            p.dirty_frame = null;
        }
        if (!area.isEmpty()) {
            try b.paint(buffer, area, fast_iframe);
            buffer.content = b.content;
            if (!fast_iframe and std.meta.eql(area, everything)) {
                buffer.top_content = b.top_content;
                buffer.chrome_content = b.chrome_content;
            }
            try b.window.present(buffer, area);
        }
    };
    try b.window.flush();
    b.engine.tidy();
    try b.wait();
    if (b.repeat) |r| if (b.now() >= r.at_ms) {
        b.repeat = .{ .code = r.code, .at_ms = b.now() + @divTrunc(1000, @max(1, b.repeat_rate)) };
        try b.keyPressed(r.code, true);
    };
    if (b.collect_at) |at| if (b.now() >= at) {
        b.collect_at = null;
        for (b.tabs.items) |t| t.input.forgetDead();
        try contexts.collect(b.engine);
    };
}

fn wait(b: *Browser) !void {
    var fds = [_]posix.pollfd{
        .{ .fd = b.window.handle(), .events = posix.POLL.IN },
        .{ .fd = b.wake, .events = posix.POLL.IN },
    };
    var left: f64 = b.engine.timeout() orelse 10_000;
    if (b.repeat) |r| left = @min(left, @as(f64, @floatFromInt(r.at_ms - b.now())));
    if (b.collect_at) |at| left = @min(left, @as(f64, @floatFromInt(at - b.now())));
    _ = try posix.poll(&fds, @ceil(std.math.clamp(left, 0, 10_000)));

    if (fds[1].revents != 0) {
        var count: u64 = 0;
        _ = linux.read(b.wake, std.mem.asBytes(&count), 8);
    }
    if (fds[0].revents == 0) return;
    try b.window.receive();
    var i: usize = 0;
    const list = &b.window.events;
    while (i < list.items.len and !b.quit) : (i += 1) {
        if (list.items[i] == .pointer_move and i + 1 < list.items.len and list.items[i + 1] == .pointer_move) continue;
        try b.handle(list.items[i]);
    }
    list.clearRetainingCapacity();
}

fn now(b: *Browser) i64 {
    return Io.Clock.awake.now(b.io).toMilliseconds();
}

fn scale(b: *const Browser, zoom: f32) f32 {
    return @as(f32, @floatFromInt(b.window.scale)) * zoom;
}

fn handle(b: *Browser, event: wayland.Event) !void {
    const t = b.current() orelse return;
    switch (event) {
        .resize => try b.resized(),
        .frame => {},
        .close => b.quit = true,
        .pointer_move => |p| try b.pointerMoved(.{ p.x, p.y }),
        .pointer_leave => {
            b.mouse = null;
            try t.input.leave();
            try b.updateHover();
        },
        .button => |button| try b.buttonEvent(button.code, button.pressed),
        .scroll => |distance| try b.scrolled(t, distance),
        .key => |key| {
            if (key.pressed) {
                b.repeat = if (b.repeat_rate > 0) .{ .code = key.code, .at_ms = b.now() + b.repeat_delay_ms } else null;
                try b.keyPressed(key.code, false);
            } else {
                if (b.repeat) |r| if (r.code == key.code) {
                    b.repeat = null;
                };
                if (!t.address_focused and t.clearing != .asking) _ = try t.input.key(key.code, false, false);
            }
        },
        .modifiers => |m| {
            b.modifiers = m;
            t.input.modifiers = .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt };
        },
        .keyboard_leave => b.repeat = null,
        .repeat_info => |info| {
            b.repeat_rate = info.rate;
            b.repeat_delay_ms = info.delay_ms;
        },
    }
}

fn scrolled(b: *Browser, t: *Tab, distance: f32) !void {
    const p = b.mouse orelse return;
    switch (b.targetAt(p)) {
        .strip => {
            b.strip.scroll(distance);
            b.hoverStrip();
            b.needs_paint = true;
        },
        .content => {
            try t.input.wheel(0, distance / t.zoom);
            try t.input.move(p[0] / t.zoom, (p[1] - chrome_height) / t.zoom);
        },
        else => {},
    }
}

fn size(b: *Browser, t: *Tab) void {
    t.core.viewport = b.viewport(t.zoom);
    t.core.pixel_ratio = b.scale(t.zoom);
    if (t.core.is_visible) b.engine.pixel_ratio = t.core.pixel_ratio;
}

fn resized(b: *Browser) !void {
    b.needs_paint = true;
    b.sizeStrip();
    const t = b.current() orelse return;
    b.strip.reveal(b.active);
    b.size(t);
    if (t.core.page) |p| try p.setViewport(t.core.viewport);
    if (t.core.next) |p| try p.setViewport(t.core.viewport);
}

fn adopt(b: *Browser) !void {
    var i: usize = 0;
    while (i < b.engine.tabs.list.items.len) : (i += 1) {
        const core = b.engine.tabs.list.items[i];
        if (!core.is_new) continue;
        core.is_new = false;
        const t = try b.insert(core, b.placeFor(core.placed_by));
        for (b.tabs.items) |from| if (from.core.id == core.placed_by) {
            t.zoom = from.zoom;
        };
        b.size(t);
        if (core.page) |p| try p.setViewport(core.viewport);
    }
}

fn placeFor(b: *const Browser, parent: u32) usize {
    const list = b.tabs.items;
    for (list, 1..) |t, after| if (t.core.id == parent) {
        var at = after;
        while (at < list.len and list[at].core.placed_by == parent) at += 1;
        return at;
    };
    return list.len;
}

fn follow(b: *Browser) !void {
    try b.adopt();
    var i: usize = 0;
    while (i < b.tabs.items.len) {
        const t = b.tabs.items[i];
        if (t.core.wants_close) {
            try b.closeTab(i);
            continue;
        }
        try t.follow();
        t.input.forgetDead();
        if (t.changed) b.needs_paint = true;
        t.changed = false;
        i += 1;
    }
    for (b.tabs.items, 0..) |t, n| if (t.core.wants_focus) {
        t.core.wants_focus = false;
        try b.activate(n);
    };
    const t = b.current() orelse return;
    if (t.has_arrived) {
        t.has_arrived = false;
        if (b.mouse) |p| try b.pointerMoved(p);
    }
    if (std.mem.eql(u8, b.title.items, t.title.items)) return;
    b.title.clearRetainingCapacity();
    try b.title.appendSlice(b.gpa, t.title.items);
    try b.window.setTitle(t.title.items);
}

fn viewport(b: *const Browser, zoom: f32) css.Viewport {
    return .{
        .width = @max(1, (@as(f32, @floatFromInt(b.window.width)) - scrollbar_width) / zoom),
        .height = b.viewHeight(zoom),
    };
}

fn viewHeight(b: *const Browser, zoom: f32) f32 {
    return @max(1, (@as(f32, @floatFromInt(b.window.height)) - chrome_height) / zoom);
}

fn maxScroll(b: *Browser) f32 {
    const p = b.page() orelse return 0;
    return @max(0, p.tree.height - b.viewHeight(b.current().?.zoom));
}

fn thumb(b: *Browser) ?[2]f32 {
    const max = b.maxScroll();
    if (max <= 0) return null;
    const track = @as(f32, @floatFromInt(b.window.height)) - chrome_height;
    const view = b.viewHeight(b.current().?.zoom);
    const length = @max(24, track * view / (max + view));
    return .{ chrome_height + (track - length) * @min(1, b.page().?.scroll[1] / max), length };
}

fn targetAt(b: *Browser, p: [2]f32) Target {
    const x, const y = p;
    if (b.menu_shown != null) if (b.menuArea() catch null) |m| {
        if (x >= m.x and x < m.x + m.width and y >= m.y and y < m.y + m.height) return .menu;
    };
    if (y < TabStrip.height) return .strip;
    if (y < chrome_height) return .address;
    if (y < chrome_height + bar_height) if (b.current()) |t| if (t.clearing != .no) return .bar;
    if (x >= @as(f32, @floatFromInt(b.window.width)) - scrollbar_width) return .scrollbar;
    return .content;
}

fn hoverStrip(b: *Browser) void {
    const p = b.mouse orelse .{ -1, -1 };
    const part = b.strip.at(p[0], p[1], b.active);
    if (std.meta.eql(part, b.strip.hovered)) return;
    b.strip.hovered = part;
    b.needs_paint = true;
}

fn pointerMoved(b: *Browser, p: [2]f32) !void {
    b.mouse = p;
    const t = b.current() orelse return;
    b.hoverStrip();
    if (b.mouse_down == .scrollbar) {
        if (b.thumb()) |bar| {
            const track = @as(f32, @floatFromInt(b.window.height)) - chrome_height - bar[1];
            if (track > 0) try b.page().?.scrollTo(null, (p[1] - b.drag_offset - chrome_height) / track * b.maxScroll());
        }
        return;
    }
    if (b.menu_shown != null) b.needs_paint = true;
    if (b.mouse_down == .content or b.targetAt(p) == .content) {
        try t.input.move(p[0] / t.zoom, (p[1] - chrome_height) / t.zoom);
    } else if (b.mouse_down == null) try t.input.leave();
    try b.updateHover();
}

fn updateHover(b: *Browser) !void {
    const t = b.current() orelse return;
    b.hoverStrip();
    const target = if (b.mouse) |p| b.targetAt(p) else .scrollbar;
    try b.window.setCursor(switch (target) {
        .address => .text,
        .content => switch (try t.input.cursor()) {
            .default => .default,
            .pointer => .pointer,
            .text => .text,
        },
        else => .default,
    });
    const link = if (target == .content) (try t.input.hoveredLink(b.engine.scratch.allocator())) orelse "" else "";
    if (std.mem.eql(u8, link, b.hovered_link.items)) return;
    b.hovered_link.clearRetainingCapacity();
    try b.hovered_link.appendSlice(b.gpa, link);
    b.needs_paint = true;
}

fn stripButton(b: *Browser, code: u32, pressed: bool, p: [2]f32) !void {
    const part = b.strip.at(p[0], p[1], b.active);
    const down = b.strip.pressed;
    b.strip.pressed = if (pressed) part else .none;
    if (pressed) {
        if (code == keys.button_left and part == .tab) try b.activate(part.tab);
        return;
    }
    if (!std.meta.eql(down, part)) return;
    switch (part) {
        .new => if (code == keys.button_left) try b.newTab(),
        .close => |i| if (code != keys.button_right) try b.closeTab(i),
        .tab => |i| if (code == keys.button_middle) try b.closeTab(i),
        .none => {},
    }
}

fn buttonEvent(b: *Browser, code: u32, pressed: bool) !void {
    const t = b.current() orelse return;
    if (code == keys.button_back) return if (pressed) t.go(-1);
    if (code == keys.button_forward) return if (pressed) t.go(1);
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
    if (target == .strip and (pressed or down == .strip or down == null)) return b.stripButton(code, pressed, p);
    b.strip.pressed = .none;
    if (pressed and target == .menu) return b.chooseAt(p);
    if (pressed and target == .bar) return if (button == .left) b.barPressed(t, p);
    if (pressed and button == .left) {
        t.input.menu = null;
        if (t.address_focused != (target == .address)) {
            t.address_focused = target == .address;
            t.address.all_selected = t.address_focused;
            b.needs_paint = true;
        } else if (target == .address) {
            t.address.all_selected = false;
            t.address.cursor = t.address.text.items.len;
            b.needs_paint = true;
        }
        if (target == .scrollbar) if (b.thumb()) |bar| {
            const on_thumb = p[1] >= bar[0] and p[1] < bar[0] + bar[1];
            b.drag_offset = if (on_thumb) p[1] - bar[0] else bar[1] / 2;
            try b.pointerMoved(p);
        };
    }
    if (pressed) {
        if (target == .content) try t.input.press(button);
        return;
    }
    if (down == .content) {
        try t.input.release(button);
        try b.updateHover();
    }
}

const Area = struct { x: f32, y: f32, width: f32, height: f32, first: usize, count: usize };

fn menuArea(b: *Browser) !?Area {
    const t = b.current() orelse return null;
    const select = t.input.menu orelse return null;
    if (!select.isConnected()) return null;
    const p: *Page = @ptrCast(@alignCast(select.document.page orelse return null));
    if (p.detached) return null;
    const r = (try geometry.rectOf(p, select)) orelse return null;
    const at = try Input.outside(p, r.x, r.y);
    const list = try Input.options(b.engine.scratch.allocator(), select);
    const bottom: f32 = @floatFromInt(b.window.height);
    const y = chrome_height + (at[1] + r.height) * t.zoom;
    const room: usize = @trunc(@max(3, (bottom - y - 4) / menu_row));
    const count = @min(list.len, room);
    const selected = forms.selectedOption(select);
    var first: usize = 0;
    for (list, 0..) |n, i| if (n == selected and i >= count) {
        first = i + 1 - count;
    };
    return .{ .x = at[0] * t.zoom, .y = y, .width = @max(80, r.width * t.zoom), .height = @as(f32, @floatFromInt(count)) * menu_row + 2, .first = first, .count = count };
}

fn chooseAt(b: *Browser, p: [2]f32) !void {
    const area = (try b.menuArea()) orelse return;
    const input = &b.current().?.input;
    const list = try Input.options(b.engine.scratch.allocator(), input.menu.?);
    const row: usize = @trunc(@max(0, (p[1] - area.y - 1) / menu_row));
    if (row < area.count) try input.choose(list[area.first + row]);
    b.needs_paint = true;
}

fn tabKey(b: *Browser, code: u32, repeat: bool) !bool {
    const m = b.modifiers;
    if (!m.ctrl or m.alt) return false;
    switch (code) {
        keys.tab => try b.cycle(!m.shift),
        keys.page_up, keys.page_down => if (m.shift) return false else try b.cycle(code == keys.page_down),
        keys.delete => if (m.shift) b.askToClear() else return false,
        else => switch (keys.character(code, false) orelse 0) {
            't' => if (!repeat) try if (m.shift) b.reopenTab() else b.newTab(),
            'w' => if (!repeat) {
                if (m.shift) b.quit = true else try b.closeTab(b.active);
            },
            '1'...'8' => |c| if (c - '1' < b.tabs.items.len) try b.activate(c - '1'),
            '9' => try b.activate(b.tabs.items.len - 1),
            else => return false,
        },
    }
    return true;
}

fn keyPressed(b: *Browser, code: u32, repeat: bool) !void {
    const m = b.modifiers;
    if (try b.tabKey(code, repeat)) return;
    const t = b.current() orelse return;
    if (m.ctrl) switch (keys.character(code, false) orelse 0) {
        'l' => {
            t.address_focused = true;
            t.address.all_selected = true;
            b.needs_paint = true;
            return;
        },
        'r' => return t.reload(if (m.shift) .reload else .no_cache),
        'q' => {
            b.quit = true;
            return;
        },
        '=', '+' => return b.setZoom(t.zoom * 1.1),
        '-' => return b.setZoom(t.zoom / 1.1),
        '0' => return b.setZoom(1),
        else => {},
    };
    if (m.alt and code == keys.left) return t.go(-1);
    if (m.alt and code == keys.right) return t.go(1);
    if (code == keys.f5) return t.reload(if (m.shift or m.ctrl) .reload else .no_cache);
    if (t.clearing == .asking) return b.barKey(t, code);
    if (t.clearing == .done) {
        t.clearing = .no;
        b.needs_paint = true;
    }
    if (t.address_focused) return b.addressKey(t, code);
    if (code == keys.esc and t.core.next != null) t.stopLoading();
    if (m.ctrl and keys.character(code, false) == 'v') try t.input.setClipboard(try b.window.paste());
    _ = try t.input.key(code, true, repeat);
    if (t.input.copied) {
        t.input.copied = false;
        try b.window.copy(t.input.clipboard.items);
    }
}

fn setZoom(b: *Browser, zoom: f32) !void {
    const t = b.current().?;
    const height = if (t.page()) |p| p.tree.height else 0;
    const position = if (height > 0) t.page().?.scroll[1] / height else 0;
    t.zoom = std.math.clamp(zoom, 0.3, 5);
    if (@abs(t.zoom - 1) < 0.04) t.zoom = 1;
    try b.resized();
    if (t.page()) |p| {
        try p.ensureLayout();
        try p.scrollTo(null, position * p.tree.height);
    }
}

fn askToClear(b: *Browser) void {
    const t = b.current() orelse return;
    const p = t.page() orelse return;
    if (site_data.siteName(b.engine.scratch.allocator(), p) catch null == null) return;
    t.clearing = .asking;
    b.needs_paint = true;
}

fn barKey(b: *Browser, t: *Tab, code: u32) !void {
    switch (code) {
        keys.enter, keys.keypad_enter => try b.clearSite(t),
        keys.esc => t.clearing = .no,
        else => return,
    }
    b.needs_paint = true;
}

const bar_buttons = [_]struct { f32, []const u8 }{ .{ 8, "Clear" }, .{ 76, "Keep" } };
const bar_button_width = 62;

fn barPressed(b: *Browser, t: *Tab, p: [2]f32) !void {
    b.needs_paint = true;
    if (t.clearing == .done) {
        t.clearing = .no;
        return;
    }
    for (bar_buttons, 0..) |x, i| if (p[0] >= x[0] and p[0] < x[0] + bar_button_width) {
        if (i == 0) try b.clearSite(t) else t.clearing = .no;
        return;
    };
}

fn clearSite(b: *Browser, t: *Tab) !void {
    const p = t.page() orelse return;
    b.engine.enter(p);
    try site_data.clearSite(b.engine, p);
    t.clearing = .done;
}

fn addressKey(b: *Browser, t: *Tab, code: u32) !void {
    b.needs_paint = true;
    switch (code) {
        keys.enter, keys.keypad_enter => {
            t.address_focused = false;
            t.address.all_selected = false;
            if (std.mem.trim(u8, t.address.text.items, " ").len == 0) return;
            var scratch: std.heap.ArenaAllocator = .init(b.gpa);
            defer scratch.deinit();
            const url = try net.fromUserInput(scratch.allocator(), b.io, t.address.text.items);
            const clean, const fragment = net.splitFragment(url);
            if (fragment != null) if (t.page()) |p| if (std.mem.eql(u8, clean, net.splitFragment(p.url)[0])) {
                return p.navigate(url, false);
            };
            try t.navigate(.{ .url = url }, .push);
        },
        keys.esc => {
            t.address_focused = false;
            t.address.all_selected = false;
            if (t.page()) |p| try t.address.set(b.gpa, p.url);
        },
        keys.backspace => t.address.erase(.backward),
        keys.delete => t.address.erase(.forward),
        keys.left => t.address.move(.backward),
        keys.right => t.address.move(.forward),
        keys.home => t.address.moveTo(0),
        keys.end => t.address.moveTo(t.address.text.items.len),
        else => {
            const c = keys.character(code, b.modifiers.shift and !b.modifiers.ctrl) orelse return;
            if (!b.modifiers.ctrl) return t.address.insert(b.gpa, &.{c});
            switch (c) {
                'a' => t.address.all_selected = t.address.text.items.len > 0,
                'c', 'x' => if (t.address.all_selected and t.address.text.items.len > 0) {
                    try b.window.copy(t.address.text.items);
                    if (c == 'x') t.address.clear();
                },
                'v' => {
                    const line = try singleLine(b.gpa, try b.window.paste());
                    defer b.gpa.free(line);
                    if (line.len > 0) try t.address.insert(b.gpa, line);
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

fn paint(b: *Browser, buffer: *wayland.Buffer, everything: Canvas.Rect, iframe_only: bool) !void {
    var canvas: Canvas = .init(buffer.pixels(), buffer.width, buffer.height);
    if (!iframe_only) b.video_area = .empty;
    const ui: Ui = .{ .canvas = &canvas, .lib = b.lib, .scale = @floatFromInt(b.window.scale) };
    const width: f32 = @floatFromInt(b.window.width);
    const height: f32 = @floatFromInt(b.window.height);
    const t = b.current() orelse return;

    canvas.clip = ui.rect(0, chrome_height, width, height - chrome_height).intersect(everything);
    if (b.page()) |shown| {
        if (shown.loader.canRender()) try shown.ensureLayout();
        shown.needs_paint = false;
        const factor = ui.scale * t.zoom;
        if (iframe_only) {
            if (b.frame_record) |rec| if (!rec.has_radius and !rec.after_overlap and rec.page.loader.canRender() and rec.page.tree.root != null) {
                const child = rec.page;
                try child.ensureLayout();
                canvas.clip = rec.clip.intersect(canvas.clip);
                canvas.tiles = .{ .top = Canvas.snap(rec.origin[1] - child.scroll[1] * factor), .width = @intCast(canvas.width) };
                defer canvas.tiles = null;
                if (Painter.backdropColor(child.tree).a != 255) canvas.fill(canvas.clip, rec.under_color);
                var inner: Painter = .{
                    .canvas = &canvas,
                    .lib = b.lib,
                    .scale = factor,
                    .x = rec.origin[0] - child.scroll[0] * factor,
                    .y = rec.origin[1] - child.scroll[1] * factor,
                    .scroll = child.scroll,
                    .video_area = &b.video_area,
                    .stage = b.engine.stage.begin(b.engine.now()),
                };
                try inner.contents(child.tree);
                try inner.selection(child);
                return;
            };
        }
        var painter: Painter = .{
            .canvas = &canvas,
            .lib = b.lib,
            .scale = factor,
            .x = @round(-shown.scroll[0] * factor),
            .y = @round(chrome_height * ui.scale - shown.scroll[1] * factor),
            .scroll = shown.scroll,
            .video_area = &b.video_area,
            .frame_record = if (iframe_only) null else &b.frame_record,
            .stage = b.engine.stage.begin(b.engine.now()),
        };
        try painter.document(shown.tree);
        if (!iframe_only) try painter.selection(shown);
    } else canvas.fill(canvas.clip, .white);

    if (iframe_only) return;

    const paint_chrome = buffer.chrome_content != b.chrome_content or !std.meta.eql(everything, Canvas.Rect{ .left = 0, .top = 0, .right = @intCast(buffer.width), .bottom = @intCast(buffer.height) });
    if (paint_chrome) {
        ui.fill(width - scrollbar_width, chrome_height, scrollbar_width, height, .rgb(0xf0f0f0));
        if (b.thumb()) |bar| ui.fill(width - scrollbar_width + 2, bar[0], scrollbar_width - 4, bar[1], .rgb(0xa0a0a0));
    }
    b.menu_shown = t.input.menu;
    try b.paintMenu(ui);
    try b.paintNotice(ui, width);
    canvas.clip = everything;
    const status = if (b.hovered_link.items.len > 0) b.hovered_link.items else if (t.core.next != null) "Loading\u{2026}" else "";
    if (status.len > 0) {
        const text_width = @min(try ui.textWidth(status), width * 0.7);
        ui.fill(0, height - 22, text_width + 16, 22, .rgb(0xe4e4e4));
        canvas.clip = ui.rect(0, height - 22, text_width + 8, 22).intersect(everything);
        try ui.text(8, height - 7, status, .rgb(0x333333));
    }

    if (paint_chrome) {
        canvas.clip = everything;
        if (t.clearing != .no) try b.paintBar(ui, t, width);
        try b.strip.paint(ui, b.tabs.items, b.active);
        ui.fill(0, TabStrip.height, width, toolbar_height, .rgb(0xe8e8e8));
        ui.fill(0, chrome_height - 1, width, 1, .rgb(0xbbbbbb));
        try b.paintAddress(ui, t, 8, width - 16);
    }
}

fn paintNotice(b: *Browser, ui: Ui, width: f32) !void {
    const notice = b.engine.liveNotice() orelse return;
    const t = b.current().?;
    if (contexts.topOf(notice.page) != t.core.page) return;
    const r = (try geometry.rectOf(notice.page, notice.node)) orelse return;
    const at = try Input.outside(notice.page, r.x, r.y + r.height);
    const text_width = @min(try ui.textWidth(notice.text), width - 40);
    const x = std.math.clamp(at[0] * t.zoom, 4, @max(4, width - text_width - 32));
    const y = @max(chrome_height + 4, chrome_height + at[1] * t.zoom + 6);
    ui.fill(x, y, text_width + 18, 28, .rgb(0x888888));
    ui.fill(x + 1, y + 1, text_width + 16, 26, .white);
    const saved = ui.canvas.clip;
    defer ui.canvas.clip = saved;
    ui.canvas.clip = ui.rect(x + 1, y + 1, text_width + 12, 26).intersect(saved);
    try ui.text(x + 9, y + 19, notice.text, .rgb(0x222222));
}

fn paintBar(b: *Browser, ui: Ui, t: *const Tab, width: f32) !void {
    const y = chrome_height;
    ui.fill(0, y, width, bar_height, .rgb(0xfff4cc));
    ui.fill(0, y + bar_height - 1, width, 1, .rgb(0xbbbbbb));
    const a = b.engine.scratch.allocator();
    const site = (if (t.page()) |p| try site_data.siteName(a, p) else null) orelse "";
    if (t.clearing == .done) return ui.text(12, y + 23, try std.fmt.allocPrint(a, "Cleared the cookies and saved data of {s}", .{site}), .rgb(0x222222));
    for (bar_buttons) |x| {
        ui.fill(x[0], y + 6, bar_button_width, 23, .rgb(0xaaaaaa));
        ui.fill(x[0] + 1, y + 7, bar_button_width - 2, 21, .rgb(0xf4f4f4));
        try ui.text(x[0] + (bar_button_width - try ui.textWidth(x[1])) / 2, y + 23, x[1], .rgb(0x222222));
    }
    try ui.text(152, y + 23, try std.fmt.allocPrint(a, "Clear the cookies and saved data of {s}?", .{site}), .rgb(0x222222));
}

fn paintMenu(b: *Browser, ui: Ui) !void {
    const area = (try b.menuArea()) orelse return;
    const a = b.engine.scratch.allocator();
    const select = b.current().?.input.menu.?;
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

fn paintAddress(b: *Browser, ui: Ui, t: *const Tab, x: f32, width: f32) !void {
    if (width < 30) return;
    const y = TabStrip.height + 6;
    const height = toolbar_height - 13;
    ui.fill(x, y, width, height, if (t.address_focused) .rgb(0x4a80d0) else .rgb(0xb8b8b8));
    ui.fill(x + 1, y + 1, width - 2, height - 2, .white);
    const saved = ui.canvas.clip;
    defer ui.canvas.clip = saved;
    ui.canvas.clip = ui.rect(x + 1, y + 1, width - 2, height - 2).intersect(saved);

    const text = t.address.text.items;
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    const parts = try Library.Text.line(ui.lib, arena.allocator(), try ui.style(14), text, 0);
    const caret = try Library.Text.caretIn(ui.lib, parts, t.address.cursor) / ui.scale;
    const shift = if (t.address_focused) @max(0, caret - (width - 20)) else 0;
    const left = x + 8 - shift;
    if (t.address_focused and t.address.all_selected) {
        ui.fill(left, y + 4, try ui.textWidth(text), height - 8, .rgb(0xb5d2ff));
    }
    try ui.text(left, y + 18, text, .rgb(0x222222));
    if (t.address_focused and !t.address.all_selected) ui.fill(left + caret, y + 4, 1, height - 8, .black);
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
