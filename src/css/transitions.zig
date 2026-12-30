//! The `transition` properties, and which changes of a style they apply to.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const css = @import("style.zig");
const Style = css.Style;
const Property = css.Property;

/// What `transition-property` lists: null stands for `all`, and `.custom` for `none` and for what is not supported.
pub const Name = ?Property;

pub const Timing = struct { duration: f32, delay: f32 };

pub const animatable = [_]Property{
    .opacity,                   .color,               .background_color,   .transform,              .transform_origin,        .width,
    .height,                    .min_width,           .min_height,         .max_width,              .max_height,              .margin_top,
    .margin_right,              .margin_bottom,       .margin_left,        .padding_top,            .padding_right,           .padding_bottom,
    .padding_left,              .border_top_width,    .border_right_width, .border_bottom_width,    .border_left_width,       .border_top_color,
    .border_right_color,        .border_bottom_color, .border_left_color,  .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius,
    .border_bottom_left_radius, .top,                 .right,              .bottom,                 .left,                    .font_size,
    .font_weight,               .line_height,         .letter_spacing,     .text_indent,            .visibility,              .box_shadow,
    .outline_width,             .outline_color,       .outline_offset,     .fill,                   .fill_opacity,            .stroke,
    .stroke_opacity,            .stroke_width,        .stop_color,         .stop_opacity,           .flex_grow,               .flex_shrink,
    .flex_basis,                .row_gap,             .column_gap,         .order,                  .z_index,                 .background_size,
    .background_position,       .border_spacing,
};

pub fn apply(arena: Allocator, s: *Style, property: Property, value: []const u8) Allocator.Error!void {
    var names: std.ArrayList(Name) = .empty;
    var durations: std.ArrayList(f32) = .empty;
    var delays: std.ArrayList(f32) = .empty;
    var pos: usize = 0;
    while (pos <= value.len) {
        const end = parser.scanTo(value, pos, ",");
        const item = parser.trim(value[pos..end]);
        pos = end + 1;
        if (item.len == 0) return;
        switch (property) {
            .transition_property => try names.append(arena, parseName(item)),
            .transition_duration => {
                const t = parseTime(item) orelse return;
                if (t < 0) return;
                try durations.append(arena, t);
            },
            .transition_delay => try delays.append(arena, parseTime(item) orelse return),
            else => {
                var name: Name = null;
                var times: [2]f32 = .{ 0, 0 };
                var count: usize = 0;
                var it: parser.ValueIterator = .{ .text = item };
                while (it.next()) |part| {
                    if (parseTime(part)) |t| {
                        if (count == 2 or (count == 0 and t < 0)) return;
                        times[count] = t;
                        count += 1;
                    } else if (!isTimingWord(part)) name = parseName(part);
                }
                try names.append(arena, name);
                try durations.append(arena, times[0]);
                try delays.append(arena, times[1]);
            },
        }
    }
    if (names.items.len > 0) s.transition_names = names.items;
    if (durations.items.len > 0) s.transition_durations = durations.items;
    if (delays.items.len > 0) s.transition_delays = delays.items;
}

fn parseName(word: []const u8) Name {
    if (std.ascii.eqlIgnoreCase(word, "all")) return null;
    return Property.fromName(word) orelse .custom;
}

/// Gives a time in milliseconds.
fn parseTime(word: []const u8) ?f32 {
    const is_ms = std.ascii.endsWithIgnoreCase(word, "ms");
    if (!is_ms and !std.ascii.endsWithIgnoreCase(word, "s")) return null;
    const number = std.fmt.parseFloat(f32, word[0 .. word.len - @as(usize, if (is_ms) 2 else 1)]) catch return null;
    if (!std.math.isFinite(number)) return null;
    return if (is_ms) number else number * 1000;
}

fn isTimingWord(word: []const u8) bool {
    if (std.mem.findScalar(u8, word, '(') != null) return true;
    for ([_][]const u8{ "ease", "ease-in", "ease-out", "ease-in-out", "linear", "step-start", "step-end", "normal", "allow-discrete" }) |w| {
        if (std.ascii.eqlIgnoreCase(word, w)) return true;
    }
    return false;
}

pub fn hasAny(s: *const Style) bool {
    for (s.transition_durations) |d| if (d > 0) return true;
    for (s.transition_delays) |d| if (d > 0) return true;
    return false;
}

/// How long a change of `property` takes, or null if it happens at once.
pub fn timingOf(s: *const Style, property: Property) ?Timing {
    var found: ?usize = if (s.transition_names.len == 0) 0 else null;
    for (s.transition_names, 0..) |name, i| if (name == null or covers(name.?.physical(s.is_rtl), property)) {
        found = i;
    };
    const i = found orelse return null;
    const durations = s.transition_durations;
    const delays = s.transition_delays;
    const t: Timing = .{
        .duration = if (durations.len == 0) 0 else durations[i % durations.len],
        .delay = if (delays.len == 0) 0 else delays[i % delays.len],
    };
    return if (t.duration + t.delay > 0) t else null;
}

fn covers(name: Property, property: Property) bool {
    if (name == property) return true;
    const p = @tagName(property);
    return switch (name) {
        .margin, .padding, .border, .border_top, .border_right, .border_bottom, .border_left, .background, .font, .outline, .flex => std.mem.startsWith(u8, p, @tagName(name)) and p[@tagName(name).len] == '_',
        .border_width => std.mem.startsWith(u8, p, "border_") and std.mem.endsWith(u8, p, "_width"),
        .border_color => std.mem.startsWith(u8, p, "border_") and std.mem.endsWith(u8, p, "_color"),
        .border_radius => std.mem.endsWith(u8, p, "_radius"),
        .inset => property == .top or property == .right or property == .bottom or property == .left,
        .gap, .grid_gap => property == .row_gap or property == .column_gap,
        .translate => property == .transform,
        else => false,
    };
}

pub fn differs(old: *const Style, new: *const Style, property: Property) bool {
    var probe = new.*;
    css.copy(&probe, old, property);
    if (std.meta.eql(probe, new.*)) return false;
    return switch (property) {
        .transform => !sameItems(old.transform, new.transform),
        .box_shadow => !sameItems(old.shadows, new.shadows),
        else => true,
    };
}

fn sameItems(a: anytype, b: @TypeOf(a)) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// Whether there are values between the two: there are none between `auto` and a length.
pub fn canInterpolate(old: *const Style, new: *const Style, property: Property) bool {
    return switch (property) {
        inline .width, .height, .min_width, .min_height, .max_width, .max_height, .flex_basis => |p| @field(old, @tagName(p)) == .value and @field(new, @tagName(p)) == .value,
        .top, .right, .bottom, .left => {
            const i = @backingInt(property) - @backingInt(Property.top);
            return old.inset[i] == .value and new.inset[i] == .value;
        },
        .margin_top, .margin_right, .margin_bottom, .margin_left => {
            const i = @backingInt(property) - @backingInt(Property.margin_top);
            return old.margin[i] == .value and new.margin[i] == .value;
        },
        .row_gap, .column_gap => {
            const i: usize = if (property == .row_gap) 0 else 1;
            return old.gap[i] == .value and new.gap[i] == .value;
        },
        .z_index => old.z_index != null and new.z_index != null,
        else => true,
    };
}

pub fn nameText(arena: Allocator, property: Property) Allocator.Error![]const u8 {
    const name = try arena.dupe(u8, @tagName(property));
    std.mem.replaceScalar(u8, name, '_', '-');
    return name;
}

/// Writes one of the properties as `getComputedStyle` gives it.
pub fn text(arena: Allocator, s: *const Style, property: Property) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (property == .transition_property) {
        if (s.transition_names.len == 0) return "all";
        for (s.transition_names, 0..) |name, i| {
            if (i > 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, if (name) |p| (if (p == .custom) "none" else try nameText(arena, p)) else "all");
        }
        return out.items;
    }
    const times = if (property == .transition_duration) s.transition_durations else s.transition_delays;
    if (times.len == 0) return "0s";
    for (times, 0..) |t, i| try out.print(arena, "{s}{d}s", .{ if (i > 0) ", " else "", t / 1000 });
    return out.items;
}
