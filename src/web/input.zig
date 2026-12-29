const std = @import("std");
const Page = @import("../Page.zig");
const css = @import("../css/style.zig");
const keys = @import("../keys.zig");
const layout = @import("../layout.zig");
const controls = @import("../media/controls.zig");
const media = @import("media.zig");
const pointer = @import("pointer.zig");
const activation = @import("activation.zig");
const b = @import("bind.zig");
const editing = @import("editing.zig");
const graphemes = @import("../font/graphemes.zig");
const Engine = @import("Engine.zig");
const events = @import("events.zig");
const forms = @import("forms.zig");
const geometry = @import("geometry.zig");
const range = @import("range.zig");
const Value = b.Value;
const Error = b.Error;
const Node = b.Node;

const Input = @This();

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,

    /// The command key does what the control key does elsewhere, but scripts can tell them apart.
    fn scriptCtrl(m: Modifiers) bool {
        return m.ctrl and !m.meta;
    }
};
pub const Button = enum(u8) { left = 0, middle = 1, right = 2 };
pub const Cursor = enum { default, pointer, text };

const Spot = struct { page: *Page, node: *Node, x: f32, y: f32 };

engine: *Engine,
modifiers: Modifiers = .{},
position: ?[2]f32 = null,
buttons: u8 = 0,
over: ?*Page = null,
pressed: ?*Page = null,
pressed_node: ?*Node = null,
anchor: ?union(enum) { point: range.Point, field: struct { node: *Node, offset: u32 } } = null,
sliding: ?*Node = null,
focused: ?*Page = null,
clicks: u32 = 0,
last_click: struct { at: f64 = -1000, x: f32 = 0, y: f32 = 0 } = .{},
clipboard: std.ArrayList(u8) = .empty,
copied: bool = false,
menu: ?*Node = null,

pub fn deinit(i: *Input) void {
    i.clipboard.deinit(i.engine.gpa);
}

pub fn setClipboard(i: *Input, text: []const u8) !void {
    i.clipboard.clearRetainingCapacity();
    try i.clipboard.appendSlice(i.engine.gpa, text);
}

fn isLive(i: *const Input, page: *const Page) bool {
    for (i.engine.pages.items) |p| if (p == page) return !p.detached;
    return false;
}

pub fn forgetDead(i: *Input) void {
    inline for (.{ "over", "pressed", "focused" }) |name| {
        if (@field(i, name)) |p| if (!i.isLive(p)) {
            @field(i, name) = null;
        };
    }
    if (i.engine.capture.page) |p| if (!i.isLive(p)) i.engine.capture.forget();
    if (i.pressed == null) {
        i.pressed_node = null;
        i.anchor = null;
        i.sliding = null;
    }
    if (i.focused == null) i.menu = null;
    if (i.pressed_node) |n| if (!n.isConnected()) {
        i.pressed_node = null;
    };
    if (i.sliding) |n| if (!n.isConnected()) {
        i.sliding = null;
    };
    if (i.menu) |n| if (!n.isConnected()) {
        i.menu = null;
    };
    if (i.anchor) |a| if (!(if (a == .point) a.point.node else a.field.node).isConnected()) {
        i.anchor = null;
    };
}

pub fn pause(i: *Input) Error!void {
    try i.leave();
    if (i.pressed) |page| if (i.isLive(page)) if (page.document.active) |n| {
        page.document.active = null;
        try page.stateChanged(n);
    };
    i.pressed = null;
    i.buttons = 0;
    i.engine.capture.is_down = false;
    i.engine.capture.forget();
    i.menu = null;
    i.forgetDead();
    try i.tellFocus("blur");
}

pub fn unpause(i: *Input) Error!void {
    try i.tellFocus("focus");
}

fn tellFocus(i: *Input, name: []const u8) Error!void {
    _ = i.begin() orelse return;
    const page = i.focusedPage() orelse return;
    if (page.document.focused) |n| _ = try events.fire(page, try b.wrap(n), "FocusEvent", name, .{ .composed = true });
    if (i.isLive(page)) _ = try events.fire(page, .object(page.window.?), "FocusEvent", name, .{});
    try i.engine.checkpoint();
}

fn dismissNotice(i: *Input) void {
    const notice = i.engine.liveNotice() orelse return;
    i.engine.notice = null;
    notice.page.needs_paint = true;
    markTop(notice.page);
}

fn begin(i: *Input) ?*Page {
    i.engine.vm.enterNative();
    i.forgetDead();
    const top = i.engine.top orelse return null;
    if (!top.loader.canRender()) return null;
    i.engine.enter(top);
    return top;
}

fn locate(top: *Page, x: f32, y: f32) Error!?Spot {
    var page = top;
    var at: [2]f32 = .{ x, y };
    while (true) {
        const node = (try geometry.hitTest(page, at[0], at[1])) orelse return null;
        const child = Page.childOf(node) orelse return .{ .page = page, .node = node, .x = at[0], .y = at[1] };
        if (!child.loader.canRender()) return .{ .page = page, .node = node, .x = at[0], .y = at[1] };
        const origin = (try frameOrigin(page, node)) orelse return null;
        at = .{ at[0] - origin[0], at[1] - origin[1] };
        page = child;
    }
}

fn aim(i: *Input, top: *Page, x: f32, y: f32) Error!?Spot {
    const capture = &i.engine.capture;
    try pointer.process(capture);
    const n = capture.node orelse return locate(top, x, y);
    const page = b.pageOfNode(n);
    if (!i.isLive(page)) return locate(top, x, y);
    const at = try inside(page, top, x, y);
    return .{ .page = page, .node = n, .x = at[0], .y = at[1] };
}

fn frameOrigin(page: *Page, node: *Node) Error!?[2]f32 {
    const r = (try geometry.rectOf(page, node)) orelse return null;
    const box = (try geometry.boxOf(page, node)) orelse return null;
    const e = box.borders();
    return .{
        r.x + e[3] + box.style.padding[3].resolve(box.width),
        r.y + e[0] + box.style.padding[0].resolve(box.width),
    };
}

fn inside(page: *Page, top: *Page, x: f32, y: f32) Error![2]f32 {
    const parent = page.parent orelse return .{ x, y };
    if (page == top) return .{ x, y };
    const outer = try inside(parent, top, x, y);
    const origin = (try frameOrigin(parent, page.frame_element.?)) orelse return outer;
    return .{ outer[0] - origin[0], outer[1] - origin[1] };
}

pub fn outside(page: *Page, x: f32, y: f32) Error![2]f32 {
    const parent = page.parent orelse return .{ x, y };
    const origin = (try frameOrigin(parent, page.frame_element.?)) orelse return .{ x, y };
    return outside(parent, x + origin[0], y + origin[1]);
}

fn mouse(i: *Input, spot: Spot, name: []const u8, button: u8, detail: u32, related: ?*Node, bubbles: bool) Error!bool {
    const is_pointer = std.mem.startsWith(u8, name, "pointer") or std.mem.eql(u8, name, "click");
    const m = i.modifiers;
    const vm = i.engine.vm;
    var fields: std.ArrayList(events.FieldValue) = .empty;
    try fields.appendSlice(b.scratch(vm), &.{
        .{ "view", .object(spot.page.window.?) },
        .{ "detail", .int(@intCast(detail)) },
        .{ "clientX", .number(spot.x) },
        .{ "clientY", .number(spot.y) },
        .{ "screenX", .number(spot.x) },
        .{ "screenY", .number(spot.y) },
        .{ "button", .int(button) },
        .{ "buttons", .int(i.buttons) },
        .{ "ctrlKey", .boolean(m.scriptCtrl()) },
        .{ "metaKey", .boolean(m.meta) },
        .{ "shiftKey", .boolean(m.shift) },
        .{ "altKey", .boolean(m.alt) },
    });
    if (is_pointer) try fields.appendSlice(b.scratch(vm), &.{
        .{ "pointerId", .int(pointer.mouse_id) },
        .{ "pointerType", try b.atom(vm, "mouse") },
        .{ "isPrimary", .true },
        .{ "width", .int(1) },
        .{ "height", .int(1) },
        .{ "pressure", .number(if (i.buttons != 0) 0.5 else 0) },
    });
    return events.fire(spot.page, try b.wrap(spot.node), if (is_pointer) "PointerEvent" else "MouseEvent", name, .{
        .bubbles = bubbles,
        .cancelable = bubbles,
        .composed = bubbles,
        .related = try b.wrapOptional(related),
        .fields = fields.items,
    });
}

pub fn move(i: *Input, x: f32, y: f32) Error!void {
    i.position = .{ x, y };
    const top = i.begin() orelse return;
    if (i.pressed) |page| {
        const at = try inside(page, top, x, y);
        if (i.sliding) |n| {
            try slide(page, n, at[0]);
            return i.engine.checkpoint();
        }
        try i.extend(page, at);
    }
    const spot = (try i.aim(top, x, y)) orelse return i.leave();
    if (i.over) |old| if (old != spot.page) try i.hover(old, null, spot);
    i.over = spot.page;
    if (media.of(spot.node)) |m| m.touched = i.engine.now();
    try i.hover(spot.page, spot.node, spot);
    if (!spot.node.isConnected()) return;
    _ = try i.mouse(spot, "pointermove", 0, 0, null, true);
    if (spot.node.isConnected()) _ = try i.mouse(spot, "mousemove", 0, 0, null, true);
    try i.engine.checkpoint();
}

pub fn leave(i: *Input) Error!void {
    i.position = null;
    _ = i.begin() orelse return;
    const page = i.over orelse return;
    i.over = null;
    if (page.document.hovered) |n| try i.hover(page, null, .{ .page = page, .node = n, .x = 0, .y = 0 });
    try i.engine.checkpoint();
}

fn hover(i: *Input, page: *Page, new: ?*Node, at: Spot) Error!void {
    const old = page.document.hovered;
    if (old == new) return;
    page.document.hovered = new;
    if (old) |n| try page.stateChanged(n);
    if (new) |n| try page.stateChanged(n);
    var spot = at;
    spot.page = page;
    if (old) |n| {
        spot.node = n;
        _ = try i.mouse(spot, "pointerout", 0, 0, new, true);
        _ = try i.mouse(spot, "mouseout", 0, 0, new, true);
        var it: ?*Node = n;
        while (it) |x| : (it = x.parent orelse x.host) {
            if (x.data != .element) continue;
            if (new) |other| if (x.contains(other)) break;
            spot.node = x;
            _ = try i.mouse(spot, "pointerleave", 0, 0, new, false);
            _ = try i.mouse(spot, "mouseleave", 0, 0, new, false);
        }
    }
    if (new) |n| if (n.isConnected()) {
        spot.node = n;
        _ = try i.mouse(spot, "pointerover", 0, 0, old, true);
        _ = try i.mouse(spot, "mouseover", 0, 0, old, true);
        var it: ?*Node = n;
        while (it) |x| : (it = x.parent orelse x.host) {
            if (x.data != .element) continue;
            if (old) |other| if (other.isConnected() and x.contains(other)) break;
            spot.node = x;
            _ = try i.mouse(spot, "pointerenter", 0, 0, old, false);
            _ = try i.mouse(spot, "mouseenter", 0, 0, old, false);
        }
    };
}

pub fn cursor(i: *Input) Error!Cursor {
    const page = i.over orelse return .default;
    if (!i.isLive(page)) return .default;
    const node = page.document.hovered orelse return .default;
    const computed = (try page.computedStyle(node)) orelse return .default;
    switch (computed.style.cursor) {
        .pointer => return .pointer,
        .text => return .text,
        .auto => {},
        else => return .default,
    }
    if (linkAt(node) != null) return .pointer;
    if (forms.isTextField(node) or Page.editingHost(node) != null) return .text;
    return .default;
}

fn linkAt(node: *Node) ?*Node {
    var it: ?*Node = node;
    while (it) |n| : (it = n.flatParent()) if ((n.isTag(.a) or n.isTag(.area)) and n.attr("href") != null) return n;
    return null;
}

pub fn hoveredLink(i: *Input, a: std.mem.Allocator) Error!?[]const u8 {
    const page = i.over orelse return null;
    if (!i.isLive(page)) return null;
    const link = linkAt(page.document.hovered orelse return null) orelse return null;
    const url = (try @import("url.zig").parse(a, link.attr("href").?, page.base_url)) orelse return null;
    return try url.format(a);
}

pub fn press(i: *Input, button: Button) Error!void {
    const top = i.begin() orelse return;
    const p = i.position orelse return;
    i.menu = null;
    i.dismissNotice();
    i.buttons |= @as(u8, switch (button) {
        .left => 1,
        .right => 2,
        .middle => 4,
    });
    i.engine.capture.is_down = true;
    const now = i.engine.now();
    i.engine.activated_at = now;
    const close = @abs(p[0] - i.last_click.x) < 4 and @abs(p[1] - i.last_click.y) < 4;
    i.clicks = if (now - i.last_click.at < 400 and close) i.clicks + 1 else 1;
    i.last_click = .{ .at = now, .x = p[0], .y = p[1] };
    const spot = (try locate(top, p[0], p[1])) orelse return;
    i.engine.tabs.activated_by = spot.page.id;
    i.pressed = spot.page;
    i.pressed_node = spot.node;
    i.anchor = null;
    i.sliding = null;
    spot.page.document.active = spot.node;
    try spot.page.stateChanged(spot.node);
    const code = @backingInt(button);
    var allowed = try i.mouse(spot, "pointerdown", code, 0, null, true);
    if (spot.node.isConnected() and i.isLive(spot.page)) {
        if (!try i.mouse(spot, "mousedown", code, i.clicks, null, true)) allowed = false;
    } else allowed = false;
    if (allowed and spot.node.isConnected() and i.isLive(spot.page)) try i.pressDefault(spot, button);
    if (button == .right and spot.node.isConnected() and i.isLive(spot.page)) _ = try i.mouse(spot, "contextmenu", code, 0, null, true);
    try i.engine.checkpoint();
}

fn pressDefault(i: *Input, spot: Spot, button: Button) Error!void {
    const page = spot.page;
    try i.focusPage(page);
    var target: ?*Node = spot.node;
    while (target) |n| : (target = n.flatParent()) if (Page.isFocusable(n)) break;
    try page.setFocus(target);
    if (button != .left or !spot.node.isConnected()) return;
    if (hasControls(spot.node)) {
        if (try partOf(page, spot.node, spot.x, spot.y) == .track) {
            i.sliding = spot.node;
            try slide(page, spot.node, spot.x);
        }
        return;
    }
    if (target) |n| {
        if (n.isTag(.select) and !forms.isDisabled(n)) {
            i.menu = n;
            page.needs_paint = true;
            markTop(page);
            return;
        }
        if (n.isTag(.input) and forms.inputType(n) == .range and !forms.isDisabled(n)) {
            i.sliding = n;
            return slide(page, n, spot.x);
        }
        if (forms.isTextField(n)) {
            const value = try forms.valueOf(page.engine.scratch.allocator(), n);
            const total: u32 = @intCast(forms.utf16Length(value));
            const offset = try fieldOffset(page, n, value, spot.x, spot.y);
            const state = try n.ensureState();
            if (i.clicks == 2) {
                state.selection = wordAround(value, offset);
            } else if (i.clicks >= 3) {
                state.selection = .{ 0, total };
            } else {
                const from = if (i.modifiers.shift) state.selection[0] else offset;
                state.selection = .{ @min(from, offset), @max(from, offset) };
                i.anchor = .{ .field = .{ .node = n, .offset = from } };
            }
            page.needs_paint = true;
            markTop(page);
            return;
        }
        if (n.isTag(.button) or n.isTag(.input)) return;
    }
    const point = (try geometry.pointAt(page, spot.x, spot.y)) orelse return range.clearSelection(page);
    if (i.clicks >= 2 and point.node.data == .text) {
        const text = point.node.data.text.items;
        const word: [2]u32 = if (i.clicks == 2) wordAround(text, point.offset) else .{ 0, range.length(point.node) };
        return range.select(page, .{ .node = point.node, .offset = word[0] }, .{ .node = point.node, .offset = word[1] });
    }
    const from = if (i.modifiers.shift and page.selection != null) range.anchorOf(page) else point;
    i.anchor = .{ .point = from };
    try range.select(page, from, point);
}

fn markTop(page: *Page) void {
    var top = page;
    while (top.parent) |p| top = p;
    top.needs_paint = true;
}

fn wordAround(text: []const u8, offset: u32) [2]u32 {
    var start = forms.byteOffset(text, offset);
    var end = start;
    while (start > 0 and isWordByte(text[start - 1])) start -= 1;
    while (end < text.len and isWordByte(text[end])) end += 1;
    return .{ @intCast(forms.unitOffset(text, start)), @intCast(forms.unitOffset(text, end)) };
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

pub fn fieldOffset(page: *Page, n: *Node, value: []const u8, x: f32, y: f32) Error!u32 {
    const shown = try geometry.fieldOffsetAt(page, n, x, y);
    const units = if (isPassword(n)) shown / 3 else forms.unitOffset(value, shown);
    return @intCast(@min(units, forms.utf16Length(value)));
}

pub fn isPassword(n: *const Node) bool {
    return n.isTag(.input) and forms.inputType(n) == .password;
}

fn extend(i: *Input, page: *Page, at: [2]f32) Error!void {
    switch (i.anchor orelse return) {
        .point => |from| if (try geometry.pointAt(page, at[0], at[1])) |to| try range.select(page, from, to),
        .field => |f| {
            const value = try forms.valueOf(page.engine.scratch.allocator(), f.node);
            const to = try fieldOffset(page, f.node, value, at[0], at[1]);
            const state = try f.node.ensureState();
            const new: [2]u32 = .{ @min(f.offset, to), @max(f.offset, to) };
            if (std.meta.eql(new, state.selection)) return;
            state.selection = new;
            markTop(page);
        },
    }
}

fn hasControls(n: *const Node) bool {
    return n.isTag(.video) and n.attr("controls") != null and media.of(n) != null;
}

fn partOf(page: *Page, n: *Node, x: f32, y: f32) Error!controls.Part {
    const origin = (try frameOrigin(page, n)) orelse return .picture;
    const box = (try geometry.boxOf(page, n)) orelse return .picture;
    const e = box.borders();
    const p = &box.style.padding;
    return controls.partAt(box.width - e[1] - e[3] - p[1].resolve(box.width) - p[3].resolve(box.width), box.height - e[0] - e[2] - p[0].resolve(box.width) - p[2].resolve(box.width), x - origin[0], y - origin[1]);
}

fn slide(page: *Page, n: *Node, x: f32) Error!void {
    if (n.isTag(.video)) {
        const origin = (try frameOrigin(page, n)) orelse return;
        const box = (try geometry.boxOf(page, n)) orelse return;
        const e = box.borders();
        const p = &box.style.padding;
        return media.control(page, n, "seek", controls.shareAt(box.width - e[1] - e[3] - p[1].resolve(box.width) - p[3].resolve(box.width), x - origin[0]));
    }
    const r = (try geometry.rectOf(page, n)) orelse return;
    const share = std.math.clamp((x - r.x - 8) / @max(1, r.width - 16), 0, 1);
    const least = number(n, "min") orelse 0;
    const most = number(n, "max") orelse 100;
    const step = @max(1e-9, number(n, "step") orelse 1);
    const value = @min(most, least + @round((most - least) * share / step) * step);
    try setNumber(page, n, value);
}

fn number(n: *const Node, name: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, n.attr(name) orelse return null) catch null;
}

fn setNumber(page: *Page, n: *Node, value: f64) Error!void {
    const a = page.engine.scratch.allocator();
    const text = try std.fmt.allocPrint(a, "{d}", .{@round(value * 1e6) / 1e6});
    if (std.mem.eql(u8, text, try forms.valueOf(a, n))) return;
    try forms.setValue(n, text);
    _ = try events.fire(page, try b.wrap(n), "Event", "input", .{ .bubbles = true, .composed = true });
}

fn endCapture(i: *Input) Error!void {
    if (i.buttons != 0) return;
    i.engine.capture.is_down = false;
    i.engine.capture.pending = null;
    try pointer.process(&i.engine.capture);
}

pub fn release(i: *Input, button: Button) Error!void {
    const top = i.begin() orelse return;
    i.buttons &= ~@as(u8, switch (button) {
        .left => 1,
        .right => 2,
        .middle => 4,
    });
    const page = i.pressed;
    const down = i.pressed_node;
    const slid = i.sliding;
    i.pressed = null;
    i.pressed_node = null;
    i.anchor = null;
    i.sliding = null;
    if (page) |x| if (x.document.active) |n| {
        x.document.active = null;
        try x.stateChanged(n);
    };
    const p = i.position orelse return i.endCapture();
    const spot = (try i.aim(top, p[0], p[1])) orelse return;
    const code = @backingInt(button);
    _ = try i.mouse(spot, "pointerup", code, 0, null, true);
    if (spot.node.isConnected() and i.isLive(spot.page)) _ = try i.mouse(spot, "mouseup", code, i.clicks, null, true);
    try i.endCapture();
    if (slid) |n| if (n.isConnected() and !n.isTag(.video)) {
        _ = try events.fire(b.pageOfNode(n), try b.wrap(n), "Event", "change", .{ .bubbles = true });
    };
    const from = down orelse return i.engine.checkpoint();
    if (page != spot.page or !i.isLive(spot.page) or !spot.node.isConnected() or !from.isConnected()) return i.engine.checkpoint();
    var target: ?*Node = spot.node;
    while (target) |n| : (target = n.flatParent()) if (n.data == .element and holds(n, from)) break;
    const n = target orelse return i.engine.checkpoint();
    const at: Spot = .{ .page = spot.page, .node = n, .x = spot.x, .y = spot.y };
    defer i.engine.tabs.wanted = .usual;
    if (button == .left) {
        if (i.modifiers.ctrl) i.wantTab();
        if (!isDisabledControl(n)) {
            const allowed = try i.mouse(at, "click", 0, i.clicks, null, true);
            if (allowed and slid == null and n == from and n.isConnected() and i.isLive(spot.page) and hasControls(n)) switch (try partOf(spot.page, n, spot.x, spot.y)) {
                .picture, .play => try media.control(spot.page, n, "toggle", 0),
                .mute => try media.control(spot.page, n, "mute", 0),
                else => {},
            };
            if (i.clicks == 2 and n.isConnected() and i.isLive(spot.page)) _ = try i.mouse(at, "dblclick", 0, 2, null, true);
        }
    } else {
        const allowed = try i.mouse(at, "auxclick", code, 1, null, true);
        if (allowed and button == .middle and i.isLive(spot.page) and n.isConnected()) if (linkAt(n)) |link| {
            i.wantTab();
            try spot.page.followLink(link);
        };
    }
    try i.engine.checkpoint();
}

fn wantTab(i: *Input) void {
    i.engine.tabs.wanted = if (i.modifiers.shift) .foreground else .background;
}

fn holds(n: *const Node, inner: *const Node) bool {
    var it: ?*const Node = inner;
    while (it) |x| : (it = x.flatParent()) if (x == n) return true;
    return false;
}

fn isDisabledControl(n: *const Node) bool {
    return switch (n.tag() orelse return false) {
        .button, .input, .select, .textarea => n.isDisabled(),
        else => n.isCustomControl() and n.isDisabled(),
    };
}

pub fn wheel(i: *Input, dx: f32, dy: f32) Error!void {
    i.dismissNotice();
    const top = i.begin() orelse return;
    const p = i.position orelse return;
    i.menu = null;
    const spot = (try locate(top, p[0], p[1])) orelse return;
    const allowed = try events.fire(spot.page, try b.wrap(spot.node), "WheelEvent", "wheel", .{ .bubbles = true, .cancelable = true, .composed = true, .fields = &.{
        .{ "view", .object(spot.page.window.?) },
        .{ "clientX", .number(spot.x) },
        .{ "clientY", .number(spot.y) },
        .{ "deltaX", .number(dx) },
        .{ "deltaY", .number(dy) },
        .{ "ctrlKey", .boolean(i.modifiers.scriptCtrl()) },
        .{ "metaKey", .boolean(i.modifiers.meta) },
        .{ "shiftKey", .boolean(i.modifiers.shift) },
    } });
    if (allowed and i.isLive(spot.page)) try scrollFrom(spot.page, spot.node, dx, dy);
    try i.engine.checkpoint();
}

fn scrollFrom(first: *Page, start: *Node, dx: f32, dy: f32) Error!void {
    var page = first;
    var from = start;
    while (true) {
        var it: ?*Node = from;
        while (it) |n| : (it = n.flatParent()) {
            if (n.data != .element or n.isTag(.html) or n.isTag(.body)) continue;
            const box = (try geometry.boxOf(page, n)) orelse continue;
            if (!box.clip or !canScroll(box.style)) continue;
            const state = try n.ensureState();
            const before = state.scroll;
            try page.scrollElement(n, before[0] + dx, before[1] + dy);
            if (!std.meta.eql(before, state.scroll)) return markTop(page);
        }
        const before = page.scroll;
        try page.scrollTo(before[0] + dx, before[1] + dy);
        if (!std.meta.eql(before, page.scroll)) return markTop(page);
        from = page.frame_element orelse return;
        page = page.parent orelse return;
    }
}

fn canScroll(s: *const css.Style) bool {
    for (s.overflow) |o| if (o == .auto or o == .scroll) return true;
    return false;
}

fn focusPage(i: *Input, page: *Page) Error!void {
    if (i.focused == page) return;
    if (i.focused) |old| {
        try old.setFocus(null);
        _ = try events.fire(old, .object(old.window.?), "FocusEvent", "blur", .{});
    }
    i.focused = page;
    var it = page;
    while (it.parent) |parent| : (it = parent) parent.document.focused = it.frame_element;
    _ = try events.fire(page, .object(page.window.?), "FocusEvent", "focus", .{});
}

pub fn focusedPage(i: *Input) ?*Page {
    if (i.focused) |p| if (i.isLive(p)) return p;
    var page = i.engine.top orelse return null;
    while (page.document.focused) |n| page = Page.childOf(n) orelse break;
    return page;
}

pub fn key(i: *Input, code: u32, pressed: bool, repeat: bool) Error!bool {
    _ = i.begin() orelse return false;
    if (pressed) i.dismissNotice();
    const page = i.focusedPage() orelse return false;
    if (pressed) {
        i.engine.activated_at = i.engine.now();
        i.engine.tabs.activated_by = page.id;
    }
    if (pressed) if (i.menu) |n| {
        if (try i.menuKey(n, code)) return true;
    };
    const m = i.modifiers;
    const info = keys.describe(code, m.shift) orelse return false;
    const target = page.document.focused orelse page.document.find(.body) orelse page.document.root;
    const value = try b.wrap(target);
    const allowed = try i.keyEvent(page, value, if (pressed) "keydown" else "keyup", info, info.key_code, repeat);
    if (!pressed) {
        if (allowed and code == keys.space and target.isConnected() and isButtonLike(target)) _ = try activation.click(target, true);
        try i.engine.checkpoint();
        return true;
    }
    if (!allowed or !i.isLive(page)) {
        try i.engine.checkpoint();
        return true;
    }
    if (info.text) |c| if (!m.ctrl and !m.alt) {
        const wanted = page.document.focused orelse page.document.find(.body) orelse page.document.root;
        if (!try i.keyEvent(page, try b.wrap(wanted), "keypress", info, c, repeat)) {
            try i.engine.checkpoint();
            return true;
        }
    };
    const used = if (i.isLive(page)) try i.keyDefault(page, code, info) else true;
    try i.engine.checkpoint();
    return used;
}

fn keyEvent(i: *Input, page: *Page, target: Value, name: []const u8, info: keys.Info, code: u32, repeat: bool) Error!bool {
    const vm = page.engine.vm;
    const m = i.modifiers;
    const is_press = std.mem.eql(u8, name, "keypress");
    return events.fire(page, target, "KeyboardEvent", name, .{ .bubbles = true, .cancelable = true, .composed = true, .fields = &.{
        .{ "view", .object(page.window.?) },
        .{ "key", try b.atom(vm, info.key) },
        .{ "code", try b.atom(vm, info.code) },
        .{ "keyCode", .int(@intCast(code)) },
        .{ "which", .int(@intCast(code)) },
        .{ "charCode", .int(if (is_press) @intCast(code) else 0) },
        .{ "repeat", .boolean(repeat) },
        .{ "ctrlKey", .boolean(m.scriptCtrl()) },
        .{ "metaKey", .boolean(m.meta) },
        .{ "shiftKey", .boolean(m.shift) },
        .{ "altKey", .boolean(m.alt) },
    } });
}

fn isButtonLike(n: *const Node) bool {
    if (n.isTag(.button) or n.isTag(.summary)) return true;
    if (!n.isTag(.input)) return false;
    return switch (forms.inputType(n)) {
        .checkbox, .radio, .submit, .reset, .button, .image => true,
        else => false,
    };
}

fn keyDefault(i: *Input, page: *Page, code: u32, info: keys.Info) Error!bool {
    const m = i.modifiers;
    const focused = page.document.focused;
    const host = if (page.selection) |r| Page.editingHost(r.start.node) else null;
    const in_field = if (focused) |n| forms.isTextField(n) else false;
    const in_editor = !in_field and host != null and focused != null;
    const editable = in_field or in_editor;
    if (focused) |n| if (hasControls(n) and !m.ctrl and !m.alt) switch (code) {
        keys.space => {
            try media.control(page, n, "toggle", 0);
            return true;
        },
        keys.left, keys.right => {
            try media.control(page, n, "move", if (code == keys.left) -5 else 5);
            return true;
        },
        else => {},
    };
    if (m.ctrl) switch (keys.character(code, false) orelse 0) {
        'a' => {
            try editing.selectAll(page);
            markTop(page);
            return true;
        },
        'c', 'x' => |c| {
            const text = try selectedText(page);
            if (text.len == 0) return true;
            try i.setClipboard(text);
            i.copied = true;
            if (c == 'x' and editable) _ = try editing.delete(page, false);
            return true;
        },
        'v' => {
            if (editable and i.clipboard.items.len > 0) _ = try editing.insertText(page, i.clipboard.items);
            return editable;
        },
        else => if (!editable) return false,
    };
    if (code == keys.tab) {
        try i.moveFocus(page, !m.shift);
        return true;
    }
    if (editable) {
        switch (code) {
            keys.backspace => _ = try editing.delete(page, false),
            keys.delete => _ = try editing.delete(page, true),
            keys.enter, keys.keypad_enter => {
                if (in_field and focused.?.isTag(.input)) {
                    try implicitSubmit(page, focused.?);
                } else _ = try editing.insertBreak(page, !m.shift);
            },
            keys.left, keys.right, keys.up, keys.down, keys.home, keys.end => {
                if (in_field) try i.moveInField(page, focused.?, code) else try i.moveInEditor(page, code);
                try reveal(page);
            },
            else => {
                const c = info.text orelse return false;
                if (m.ctrl or m.alt) return false;
                _ = try editing.insertText(page, &.{@intCast(c)});
            },
        }
        markTop(page);
        return true;
    }
    if (focused) |n| {
        if (code == keys.enter or code == keys.keypad_enter) {
            if (n.isTag(.a) or n.isTag(.button) or n.isTag(.summary)) {
                if (m.ctrl) i.wantTab();
                defer i.engine.tabs.wanted = .usual;
                _ = try activation.click(n, true);
                return true;
            }
            if (n.isTag(.input)) {
                if (isButtonLike(n) and forms.inputType(n) != .checkbox and forms.inputType(n) != .radio) _ = try activation.click(n, true) else try implicitSubmit(page, n);
                return true;
            }
        }
        if (code == keys.space and (isButtonLike(n) or n.isTag(.select))) {
            if (n.isTag(.select)) {
                i.menu = n;
                markTop(page);
            }
            return true;
        }
        if (n.isTag(.select) and (code == keys.up or code == keys.down)) {
            try stepOption(page, n, code == keys.down);
            return true;
        }
        if (n.isTag(.input) and forms.inputType(n) == .range) {
            const step = number(n, "step") orelse 1;
            const now = std.fmt.parseFloat(f64, try forms.valueOf(page.engine.scratch.allocator(), n)) catch 0;
            const change: f64 = switch (code) {
                keys.left, keys.down => -step,
                keys.right, keys.up => step,
                else => return false,
            };
            try setNumber(page, n, std.math.clamp(now + change, number(n, "min") orelse 0, number(n, "max") orelse 100));
            _ = try events.fire(page, try b.wrap(n), "Event", "change", .{ .bubbles = true });
            return true;
        }
    }
    const height = page.viewport.height * 0.9;
    const start = focused orelse page.document.find(.body) orelse return false;
    switch (code) {
        keys.up => try scrollFrom(page, start, 0, -50),
        keys.down => try scrollFrom(page, start, 0, 50),
        keys.left => try scrollFrom(page, start, -50, 0),
        keys.right => try scrollFrom(page, start, 50, 0),
        keys.page_up => try scrollFrom(page, start, 0, -height),
        keys.page_down => try scrollFrom(page, start, 0, height),
        keys.space => try scrollFrom(page, start, 0, if (m.shift) -height else height),
        keys.home => try scrollFrom(page, start, 0, -1e7),
        keys.end => try scrollFrom(page, start, 0, 1e7),
        else => return false,
    }
    return true;
}

fn implicitSubmit(page: *Page, n: *Node) Error!void {
    if (page.focus_value) |before| {
        const now = try forms.valueOf(page.engine.scratch.allocator(), n);
        if (!std.mem.eql(u8, before, now)) {
            page.focus_value = try page.keep(now);
            _ = try events.fire(page, try b.wrap(n), "Event", "change", .{ .bubbles = true });
        }
    }
    const form = forms.formOf(n) orelse return;
    var it: ?*Node = form.following(form);
    while (it) |x| : (it = x.following(form)) {
        const submits = (x.isTag(.button) and std.ascii.eqlIgnoreCase(x.attr("type") orelse "submit", "submit")) or
            (x.isTag(.input) and (forms.inputType(x) == .submit or forms.inputType(x) == .image));
        if (!submits) continue;
        if (!forms.isDisabled(x)) _ = try activation.click(x, true);
        return;
    }
    try forms.requestSubmit(form, null);
}

fn selectedText(page: *Page) Error![]const u8 {
    const a = page.engine.scratch.allocator();
    if (page.document.focused) |n| if (forms.isTextField(n)) {
        if (isPassword(n)) return "";
        const value = try forms.valueOf(a, n);
        const s = (try n.ensureState()).selection;
        return value[forms.byteOffset(value, s[0])..forms.byteOffset(value, s[1])];
    };
    return if (page.selection) |r| range.text(a, r) else "";
}

fn moveFocus(i: *Input, page: *Page, forward: bool) Error!void {
    const root = page.document.root;
    var first: ?*Node = null;
    var last: ?*Node = null;
    var previous: ?*Node = null;
    var next: ?*Node = null;
    var passed = page.document.focused == null;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        if (n == page.document.focused) {
            previous = last;
            passed = true;
            continue;
        }
        if (!Page.isFocusable(n)) continue;
        if (n.attr("tabindex")) |t| if (std.mem.startsWith(u8, std.mem.trim(u8, t, " "), "-")) continue;
        if ((try geometry.rectOf(page, n)) == null) continue;
        if (first == null) first = n;
        if (passed and next == null) next = n;
        last = n;
    }
    const target = if (forward) next orelse first else previous orelse last;
    try i.focusPage(page);
    try page.setFocus(target orelse return);
    if (target.?.isTag(.input) and forms.isTextField(target.?)) try editing.selectAll(page);
    try reveal(page);
    markTop(page);
}

fn reveal(page: *Page) Error!void {
    const n = page.document.focused orelse return;
    const r = (try geometry.rectOf(page, n)) orelse return;
    if (r.y < 0 or (r.y + r.height > page.viewport.height and r.height < page.viewport.height)) try page.scrollIntoView(n);
}

fn moveInField(i: *Input, page: *Page, n: *Node, code: u32) Error!void {
    const value = try forms.valueOf(page.engine.scratch.allocator(), n);
    const state = try n.ensureState();
    var s = state.selection;
    const total: u32 = @intCast(forms.utf16Length(value));
    const backwards = s[0] != s[1] and state.selection_backward;
    const at = if (backwards) s[0] else s[1];
    const fixed = if (backwards) s[1] else s[0];
    const byte = forms.byteOffset(value, at);
    const line_start = if (std.mem.findScalarLast(u8, value[0..byte], '\n')) |x| x + 1 else 0;
    const line_end = std.mem.findScalarPos(u8, value, byte, '\n') orelse value.len;
    var to: usize = byte;
    const flips = (code == keys.left or code == keys.right) and try geometry.isRightToLeft(page, n);
    switch (if (!flips) code else @as(u32, if (code == keys.left) keys.right else keys.left)) {
        keys.left => if (!i.modifiers.shift and s[0] != s[1]) {
            to = forms.byteOffset(value, s[0]);
        } else if (byte > 0) {
            to = graphemes.previous(value, byte);
            if (i.modifiers.ctrl) while (to > 0 and !(isWordByte(value[to]) and !isWordByte(value[to - 1]))) {
                to -= 1;
            };
        },
        keys.right => if (!i.modifiers.shift and s[0] != s[1]) {
            to = forms.byteOffset(value, s[1]);
        } else if (byte < value.len) {
            to = graphemes.next(value, byte);
            if (i.modifiers.ctrl) while (to < value.len and !(isWordByte(value[to - 1]) and !isWordByte(value[to]))) {
                to += 1;
            };
        },
        keys.home => to = line_start,
        keys.end => to = line_end,
        keys.up => if (line_start == 0) {
            to = 0;
        } else {
            const start = if (std.mem.findScalarLast(u8, value[0 .. line_start - 1], '\n')) |x| x + 1 else 0;
            to = @min(line_start - 1, start + (byte - line_start));
        },
        keys.down => if (line_end == value.len) {
            to = value.len;
        } else {
            const end = std.mem.findScalarPos(u8, value, line_end + 1, '\n') orelse value.len;
            to = @min(end, line_end + 1 + (byte - line_start));
        },
        else => {},
    }
    while (to > 0 and to < value.len and value[to] & 0xC0 == 0x80) to -= 1;
    const offset: u32 = @min(total, @as(u32, @intCast(forms.unitOffset(value, to))));
    s = if (i.modifiers.shift) .{ @min(fixed, offset), @max(fixed, offset) } else .{ offset, offset };
    state.selection_backward = i.modifiers.shift and offset < fixed;
    state.selection = s;
}

fn moveInEditor(i: *Input, page: *Page, code: u32) Error!void {
    const r = page.selection orelse return;
    const shift = i.modifiers.shift;
    const from = range.focusOf(page);
    var to = from;
    switch (code) {
        keys.left, keys.right => {
            const forward = (code == keys.right) != try geometry.isRightToLeft(page, from.node);
            if (!shift and !r.isCollapsed()) {
                to = if (forward) r.end else r.start;
            } else to = editing.step(page, from, forward) orelse return;
        },
        else => {
            const caret = (try geometry.caretRect(page, from)) orelse return;
            const middle = caret.y + caret.height / 2;
            const x = switch (code) {
                keys.home, keys.end => if ((code == keys.home) != try geometry.isRightToLeft(page, from.node)) 0 else page.viewport.width - 1,
                else => caret.x,
            };
            const y = switch (code) {
                keys.up => middle - caret.height * 1.2,
                keys.down => middle + caret.height * 1.2,
                else => middle,
            };
            const host = Page.editingHost(from.node) orelse return;
            const area = (try geometry.rectOf(page, host)) orelse return;
            to = (try geometry.pointAt(page, std.math.clamp(x, area.x + 1, area.x + area.width - 1), y)) orelse return;
            if (Page.editingHost(to.node) != host) return;
        },
    }
    try range.select(page, if (shift) range.anchorOf(page) else to, to);
}

pub fn options(a: std.mem.Allocator, select: *Node) std.mem.Allocator.Error![]const *Node {
    var out: std.ArrayList(*Node) = .empty;
    var it: ?*Node = select.following(select);
    while (it) |n| : (it = n.following(select)) if (n.isTag(.option)) try out.append(a, n);
    return out.items;
}

pub fn choose(i: *Input, option: *Node) Error!void {
    _ = i.begin() orelse return;
    const select = i.menu orelse return;
    i.menu = null;
    const page = b.pageOfNode(select);
    markTop(page);
    if (forms.isDisabled(option) or forms.selectedOption(select) == option) return;
    try pick(page, select, option);
    try i.engine.checkpoint();
}

fn pick(page: *Page, select: *Node, option: *Node) Error!void {
    try forms.select(select, option);
    const v = try b.wrap(select);
    _ = try events.fire(page, v, "Event", "input", .{ .bubbles = true, .composed = true });
    _ = try events.fire(page, v, "Event", "change", .{ .bubbles = true });
}

fn stepOption(page: *Page, select: *Node, forward: bool) Error!void {
    const list = try options(page.engine.scratch.allocator(), select);
    if (list.len == 0) return;
    const current = forms.selectedOption(select);
    var at: usize = 0;
    for (list, 0..) |n, k| if (n == current) {
        at = k;
    };
    const next = if (forward) @min(at + 1, list.len - 1) else at -| 1;
    if (list[next] != current) try pick(page, select, list[next]);
}

fn menuKey(i: *Input, select: *Node, code: u32) Error!bool {
    const page = b.pageOfNode(select);
    switch (code) {
        keys.esc, keys.enter, keys.keypad_enter, keys.space => i.menu = null,
        keys.up, keys.down => try stepOption(page, select, code == keys.down),
        else => return false,
    }
    markTop(page);
    try i.engine.checkpoint();
    return true;
}
