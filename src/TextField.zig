const std = @import("std");
const Allocator = std.mem.Allocator;

const TextField = @This();

text: std.ArrayList(u8) = .empty,
cursor: usize = 0,
all_selected: bool = false,

const Direction = enum { backward, forward };

pub fn set(f: *TextField, gpa: Allocator, text: []const u8) !void {
    const copy = try gpa.dupe(u8, text);
    f.text.deinit(gpa);
    f.text = .fromOwnedSlice(copy);
    f.cursor = text.len;
}

pub fn insert(f: *TextField, gpa: Allocator, text: []const u8) !void {
    if (f.all_selected) f.clear();
    try f.text.insertSlice(gpa, f.cursor, text);
    f.cursor += text.len;
}

pub fn clear(f: *TextField) void {
    f.text.clearRetainingCapacity();
    f.cursor = 0;
    f.all_selected = false;
}

pub fn neighbour(f: *TextField, direction: Direction) usize {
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

pub fn erase(f: *TextField, direction: Direction) void {
    if (f.all_selected) return f.clear();
    const other = f.neighbour(direction);
    const start = @min(f.cursor, other);
    f.text.replaceRangeAssumeCapacity(start, @max(f.cursor, other) - start, &.{});
    f.cursor = start;
}

pub fn move(f: *TextField, direction: Direction) void {
    if (f.all_selected) return f.moveTo(if (direction == .backward) 0 else f.text.items.len);
    f.cursor = f.neighbour(direction);
}

pub fn moveTo(f: *TextField, position: usize) void {
    f.cursor = position;
    f.all_selected = false;
}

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
