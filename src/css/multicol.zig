const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const values = @import("values.zig");
const css = @import("style.zig");
const Style = css.Style;
const Property = css.Property;

pub const Break = enum {
    auto,
    avoid,
    avoid_page,
    avoid_column,
    column,
    page,
    left,
    right,
    recto,
    verso,

    pub fn forces(b: Break) bool {
        return b == .column;
    }

    pub fn avoids(b: Break) bool {
        return b == .avoid or b == .avoid_column;
    }
};

const max_count = 65535;
const any_units: values.Units = .{ .em = 16, .rem = 16, .viewport = .{ .width = 1000, .height = 800 } };

fn word(comptime T: type, value: []const u8) ?T {
    var buf: [16]u8 = undefined;
    if (value.len > buf.len) return null;
    for (value, 0..) |c, i| {
        if (c == '_') return null;
        buf[i] = if (c == '-') '_' else std.ascii.toLower(c);
    }
    return std.meta.stringToEnum(T, buf[0..value.len]);
}

fn parseCount(value: []const u8) ?u32 {
    if (value.len == 0) return null;
    const digits = if (value[0] == '+') value[1..] else value;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u32, digits, 10) catch max_count;
    return if (n == 0) null else @min(n, max_count);
}

const Count = union(enum) { auto, number: u32 };

fn countOf(value: []const u8) ?Count {
    if (std.ascii.eqlIgnoreCase(value, "auto")) return .auto;
    return .{ .number = parseCount(value) orelse return null };
}

const Width = union(enum) { auto, px: f32 };

fn widthOf(value: []const u8, units: values.Units) ?Width {
    if (std.ascii.eqlIgnoreCase(value, "auto")) return .auto;
    const v = (values.parseLength(value, units) orelse return null).value;
    if (v.percent != 0 or std.mem.findScalar(u8, value, '%') != null) return null;
    if (v.px < 0) return if (std.mem.findScalar(u8, value, '(') != null) .{ .px = 0 } else null;
    return .{ .px = v.px };
}

const Pair = struct { count: Count = .auto, width: Width = .auto };

fn pairOf(value: []const u8, units: values.Units) ?Pair {
    var it: parser.ValueIterator = .{ .text = value };
    var out: Pair = .{};
    var autos: usize = 0;
    var parts: usize = 0;
    while (it.next()) |part| {
        parts += 1;
        if (std.ascii.eqlIgnoreCase(part, "auto")) {
            autos += 1;
        } else if (parseCount(part)) |n| {
            if (out.count != .auto) return null;
            out.count = .{ .number = n };
        } else {
            if (out.width != .auto) return null;
            out.width = widthOf(part, units) orelse return null;
        }
    }
    return if (parts == 0 or parts > 2 or autos > 2) null else out;
}

fn aliased(property: Property, value: []const u8) ?Break {
    const Page = enum { auto, always, avoid, left, right };
    const Column = enum { auto, always, avoid };
    return switch (property) {
        .page_break_before, .page_break_after => switch (word(Page, value) orelse return null) {
            .auto => .auto,
            .always => .page,
            .avoid => .avoid,
            .left => .left,
            .right => .right,
        },
        .column_break_before, .column_break_after => switch (word(Column, value) orelse return null) {
            .auto => .auto,
            .always => .column,
            .avoid => .avoid_column,
        },
        else => null,
    };
}

fn inside(property: Property, value: []const u8) ?Break {
    const v = word(Break, value) orelse return null;
    return switch (property) {
        .page_break_inside, .column_break_inside => if (v == .auto or v == .avoid) v else null,
        else => switch (v) {
            .auto, .avoid, .avoid_page, .avoid_column => v,
            else => null,
        },
    };
}

pub fn plainName(name: []const u8) []const u8 {
    const prefix = "-webkit-";
    if (!std.mem.startsWith(u8, name, "-webkit-column") or std.mem.startsWith(u8, name, "-webkit-column-break")) return name;
    return name[prefix.len..];
}

pub fn target(property: Property) Property {
    return switch (property) {
        .page_break_before, .column_break_before => .break_before,
        .page_break_after, .column_break_after => .break_after,
        .page_break_inside, .column_break_inside => .break_inside,
        else => property,
    };
}

pub fn apply(s: *Style, property: Property, value: []const u8, units: values.Units) void {
    switch (property) {
        .columns => {
            const pair = pairOf(value, units) orelse return;
            setCount(s, pair.count);
            setWidth(s, pair.width);
        },
        .column_count => setCount(s, countOf(value) orelse return),
        .column_width => setWidth(s, widthOf(value, units) orelse return),
        .column_fill => s.column_fill_auto = (word(enum { auto, balance }, value) orelse return) == .auto,
        .column_span => s.column_span_all = (word(enum { none, all }, value) orelse return) == .all,
        .break_before => s.break_before = word(Break, value) orelse return,
        .break_after => s.break_after = word(Break, value) orelse return,
        .page_break_before, .column_break_before => s.break_before = aliased(property, value) orelse return,
        .page_break_after, .column_break_after => s.break_after = aliased(property, value) orelse return,
        .break_inside, .page_break_inside, .column_break_inside => s.break_inside = inside(property, value) orelse return,
        .orphans => s.orphans = parseCount(value) orelse return,
        .widows => s.widows = parseCount(value) orelse return,
        else => {},
    }
}

fn setCount(s: *Style, count: Count) void {
    s.column_count = if (count == .number) count.number else 0;
}

fn setWidth(s: *Style, width: Width) void {
    s.column_width = if (width == .px) width.px else null;
}

pub fn copy(dst: *Style, src: *const Style, property: Property) void {
    switch (property) {
        .columns => {
            dst.column_count = src.column_count;
            dst.column_width = src.column_width;
        },
        .column_rule => dst.column_rule = src.column_rule,
        .column_rule_width => dst.column_rule.width = src.column_rule.width,
        .column_rule_style => dst.column_rule.style = src.column_rule.style,
        .column_rule_color => dst.column_rule.color = src.column_rule.color,
        .column_fill => dst.column_fill_auto = src.column_fill_auto,
        .column_span => dst.column_span_all = src.column_span_all,
        inline .column_count, .column_width, .break_before, .break_after, .break_inside, .orphans, .widows => |p| @field(dst, @tagName(p)) = @field(src, @tagName(p)),
        else => {},
    }
}

pub fn accepts(property: Property, value: []const u8) bool {
    if (values.isWideKeyword(value)) return true;
    return switch (property) {
        .columns => pairOf(value, any_units) != null,
        .column_count => countOf(value) != null,
        .column_width => widthOf(value, any_units) != null,
        .column_fill => word(enum { auto, balance }, value) != null,
        .column_span => word(enum { none, all }, value) != null,
        .break_before, .break_after => word(Break, value) != null,
        .page_break_before, .page_break_after, .column_break_before, .column_break_after => aliased(property, value) != null,
        .break_inside, .page_break_inside, .column_break_inside => inside(property, value) != null,
        .orphans, .widows => parseCount(value) != null,
        .column_rule => css.parseRule(value, any_units) != null,
        .column_rule_width => css.parseBorderWidth(value, any_units) != null,
        .column_rule_style => css.parseBorderStyle(value) != null,
        .column_rule_color => std.ascii.eqlIgnoreCase(value, "currentcolor") or @import("color.zig").parse(value) != null,
        else => true,
    };
}

pub fn longhand(a: Allocator, shorthand: []const u8, value: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    const is_columns = std.mem.eql(u8, shorthand, "columns");
    if (is_columns == std.mem.startsWith(u8, name, "column-rule")) return null;
    if (values.isWideKeyword(value)) return value;
    if (is_columns) {
        const pair = pairOf(value, any_units) orelse return "";
        const wants_count = std.mem.eql(u8, name, "column-count");
        if (!wants_count and !std.mem.eql(u8, name, "column-width")) return null;
        var it: parser.ValueIterator = .{ .text = value };
        while (it.next()) |part| if (!std.ascii.eqlIgnoreCase(part, "auto") and (parseCount(part) != null) == wants_count) return if (std.mem.eql(u8, part, "0")) "0px" else part;
        std.debug.assert(if (wants_count) pair.count == .auto else pair.width == .auto);
        return "auto";
    }
    const rule = css.parseRule(value, any_units) orelse return "";
    var it: parser.ValueIterator = .{ .text = value };
    if (std.mem.eql(u8, name, "column-rule-style")) return @tagName(rule.style);
    const wants_width = std.mem.eql(u8, name, "column-rule-width");
    if (!wants_width and !std.mem.eql(u8, name, "column-rule-color")) return null;
    while (it.next()) |part| {
        const is_width = css.parseBorderWidth(part, any_units) != null;
        if (wants_width and is_width) return part;
        if (!wants_width and !is_width and css.parseBorderStyle(part) == null) return part;
    }
    return if (wants_width) "medium" else try a.dupe(u8, "currentcolor");
}

test "column properties accept what the specification allows and nothing else" {
    const good = [_]struct { Property, []const u8 }{
        .{ .columns, "2" },                      .{ .columns, "10em" },       .{ .columns, "auto 3" },            .{ .columns, "3 auto" },
        .{ .columns, "auto" },                   .{ .columns, "auto auto" },  .{ .columns, "100px 2" },           .{ .columns, "calc(1px + 2em)" },
        .{ .column_count, "1000000" },           .{ .column_width, "0" },     .{ .column_fill, "BALANCE" },       .{ .column_span, "all" },
        .{ .break_before, "avoid-column" },      .{ .break_after, "column" }, .{ .break_inside, "avoid" },        .{ .page_break_before, "always" },
        .{ .column_break_after, "always" },      .{ .orphans, "3" },          .{ .column_rule, "1px solid red" }, .{ .column_rule, "dotted" },
        .{ .column_rule_color, "CurrentColor" },
    };
    for (good) |c| try std.testing.expect(accepts(c[0], c[1]));
    const bad = [_]struct { Property, []const u8 }{
        .{ .columns, "2 3" },                    .{ .columns, "1px 2px" },     .{ .columns, "auto auto auto" },   .{ .columns, "1px 0" },
        .{ .columns, "-1" },                     .{ .column_count, "0" },      .{ .column_count, "1.5" },         .{ .column_count, "2px" },
        .{ .column_width, "10%" },               .{ .column_width, "-1px" },   .{ .column_width, "3" },           .{ .column_span, "2" },
        .{ .break_before, "always" },            .{ .break_inside, "column" }, .{ .page_break_before, "column" }, .{ .column_break_before, "page" },
        .{ .orphans, "0" },                      .{ .widows, "1px" },          .{ .column_rule, "1px 2px" },      .{ .column_rule, "7" },
        .{ .page_break_inside, "avoid-column" },
    };
    for (bad) |c| std.testing.expect(!accepts(c[0], c[1])) catch |e| {
        std.debug.print("{t}: {s}\n", .{ c[0], c[1] });
        return e;
    };
}
