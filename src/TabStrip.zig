const std = @import("std");
const Ui = @import("Ui.zig");
const Tab = @import("Tab.zig");

const TabStrip = @This();

width: f32 = 0,
count: usize = 0,
offset: f32 = 0,
hovered: Part = .none,
pressed: Part = .none,

pub const height = 34;
const widest = 220;
const narrowest = 76;
const button = 32;
const close_size = 20;

pub const Part = union(enum) { none, new, tab: usize, close: usize };

fn room(s: *const TabStrip) f32 {
    return @max(0, s.width - button);
}

pub fn tabWidth(s: *const TabStrip) f32 {
    const share = @floor(s.room() / @as(f32, @floatFromInt(@max(1, s.count))));
    return std.math.clamp(share, narrowest, widest);
}

fn overflow(s: *const TabStrip) f32 {
    return @max(0, s.tabWidth() * @as(f32, @floatFromInt(s.count)) - s.room());
}

pub fn left(s: *const TabStrip, i: usize) f32 {
    return s.tabWidth() * @as(f32, @floatFromInt(i)) - s.offset;
}

pub fn scroll(s: *TabStrip, distance: f32) void {
    s.offset = @round(std.math.clamp(s.offset + distance, 0, s.overflow()));
}

pub fn reveal(s: *TabStrip, i: usize) void {
    const x = s.left(i);
    if (x < 0) s.offset += x;
    if (x + s.tabWidth() > s.room()) s.offset += x + s.tabWidth() - s.room();
    s.scroll(0);
}

pub fn newLeft(s: *const TabStrip) f32 {
    return @min(s.room(), s.tabWidth() * @as(f32, @floatFromInt(s.count)));
}

pub fn at(s: *const TabStrip, x: f32, y: f32, active: usize) Part {
    if (y < 0 or y >= height or x < 0) return .none;
    const new = s.newLeft();
    if (x >= new) return if (x < new + button) .new else .none;
    const i: usize = @trunc((x + s.offset) / s.tabWidth());
    if (i >= s.count) return .none;
    const from = s.closeLeft(i);
    return if (s.hasClose(i, active) and x >= from and x < from + close_size) .{ .close = i } else .{ .tab = i };
}

fn closeLeft(s: *const TabStrip, i: usize) f32 {
    return s.left(i) + s.tabWidth() - close_size - 6;
}

fn hasClose(s: *const TabStrip, i: usize, active: usize) bool {
    return i == active or s.tabWidth() >= 100;
}

pub fn paint(s: *TabStrip, ui: Ui, tabs: []const *Tab, active: usize) !void {
    const canvas = ui.canvas;
    const everything = canvas.clip;
    defer canvas.clip = everything;
    ui.fill(0, 0, s.width, height, .rgb(0xd2d2d2));
    canvas.clip = ui.rect(0, 0, s.newLeft(), height).intersect(everything);
    const whole = canvas.clip;
    const width = s.tabWidth();
    for (tabs, 0..) |t, i| {
        const x = s.left(i);
        if (x + width <= 0 or x >= s.newLeft()) continue;
        const is_active = i == active;
        const is_hovered = switch (s.hovered) {
            .tab, .close => |h| h == i,
            else => false,
        };
        if (is_active) {
            ui.fill(x, 4, width, height - 4, .rgb(0xbbbbbb));
            ui.fill(x + 1, 5, width - 2, height - 5, .rgb(0xe8e8e8));
        } else {
            if (is_hovered) ui.fill(x, 4, width, height - 4, .rgb(0xdcdcdc));
            if (i + 1 != active) ui.fill(x + width - 1, 10, 1, height - 18, .rgb(0xb4b4b4));
        }
        const has_close = s.hasClose(i, active);
        const start = x + 10;
        const end = if (has_close) s.closeLeft(i) - 2 else x + width - 8;
        canvas.clip = ui.rect(start, 0, @max(0, end - start), height).intersect(whole);
        const text_left = start + try paintIcon(ui, t, start);
        if (end - text_left > 12) try ui.text(text_left, 23, try t.labelFor(ui, end - text_left), .rgb(if (is_active) 0x222222 else 0x444444));
        canvas.clip = whole;
        if (has_close) try s.paintClose(ui, i);
    }
    canvas.clip = everything;
    if (s.hovered == .new) ui.fill(s.newLeft() + 4, 7, button - 8, 22, .rgb(0xbebebe));
    const middle = s.newLeft() + button / 2;
    ui.fill(middle - 5, 17, 11, 1, .rgb(0x333333));
    ui.fill(middle, 12, 1, 11, .rgb(0x333333));
}

fn paintIcon(ui: Ui, t: *Tab, x: f32) !f32 {
    if (t.isLoading()) {
        for ([_]f32{ 1, 6, 11 }) |dot| ui.fill(x + dot, 17, 3, 3, .rgb(0x4a80d0));
        return 22;
    }
    const image = t.icon() orelse return 0;
    try image.draw(ui.lib, ui.canvas, .{ 16, 16 }, x * ui.scale, 10 * ui.scale, 16 * ui.scale, 16 * ui.scale, false);
    return 22;
}

fn paintClose(s: *const TabStrip, ui: Ui, i: usize) !void {
    const x = s.closeLeft(i);
    if (std.meta.eql(s.hovered, Part{ .close = i })) ui.fill(x, 9, close_size, close_size, .rgb(0xbebebe));
    const width = try ui.textWidth("\u{d7}");
    try ui.text(x + (close_size - width) / 2, 24, "\u{d7}", .rgb(0x444444));
}

test "tabs shrink, then scroll" {
    const expectEqual = std.testing.expectEqual;
    var s: TabStrip = .{ .width = 1000, .count = 1 };
    try expectEqual(widest, s.tabWidth());
    try expectEqual(Part.new, s.at(225, 10, 0));
    try expectEqual(Part{ .tab = 0 }, s.at(5, 10, 0));
    try expectEqual(Part{ .close = 0 }, s.at(widest - 10, 10, 0));
    try expectEqual(Part.none, s.at(500, 10, 0));
    s.count = 8;
    try expectEqual(121, s.tabWidth());
    s.count = 40;
    try expectEqual(narrowest, s.tabWidth());
    s.reveal(39);
    try expectEqual(1000 - button, s.left(39) + narrowest);
    try expectEqual(Part{ .tab = 39 }, s.at(1000 - button - 60, 10, 0));
    try expectEqual(Part.new, s.at(1000 - button + 2, 10, 0));
    s.reveal(0);
    try expectEqual(0, s.offset);
    s.scroll(1e9);
    s.count = 2;
    s.scroll(0);
    try expectEqual(0, s.offset);
    s.width = 0;
    _ = s.at(3, 3, 0);
}
