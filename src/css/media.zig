const std = @import("std");
const parser = @import("parser.zig");
const values = @import("values.zig");
const Viewport = @import("style.zig").Viewport;

pub fn matches(text: []const u8, viewport: Viewport) bool {
    var pos: usize = 0;
    while (true) {
        const end = parser.scanTo(text, pos, ",");
        if (query(parser.trim(text[pos..end]), viewport)) return true;
        if (end >= text.len) return false;
        pos = end + 1;
    }
}

fn query(text: []const u8, viewport: Viewport) bool {
    var it: parser.ValueIterator = .{ .text = text };
    var result = true;
    var negate = false;
    while (it.next()) |part| {
        const eql = std.ascii.eqlIgnoreCase;
        if (eql(part, "and") or eql(part, "only")) continue;
        if (eql(part, "or")) return result or query(it.text[it.pos..], viewport);
        if (eql(part, "not")) {
            negate = true;
        } else if (part[0] == '(') {
            const inner = parser.trim(std.mem.trim(u8, part, "()"));
            result = result and feature(inner, viewport);
        } else {
            result = result and (eql(part, "all") or eql(part, "screen"));
        }
    }
    return result != negate;
}

fn feature(text: []const u8, viewport: Viewport) bool {
    const eql = std.ascii.eqlIgnoreCase;
    if (std.mem.findAny(u8, text, "<>=") != null) return range(text, viewport);
    const raw_name, const raw_value = std.mem.cutScalar(u8, text, ':') orelse
        return eql(text, "color") or eql(text, "hover") or eql(text, "width") or eql(text, "height");
    const name = parser.trim(raw_name);
    const value = parser.trim(raw_value);
    if (eql(name, "min-width")) return viewport.width >= (length(value, viewport) orelse return false);
    if (eql(name, "max-width")) return viewport.width <= (length(value, viewport) orelse return false);
    if (eql(name, "min-height")) return viewport.height >= (length(value, viewport) orelse return false);
    if (eql(name, "max-height")) return viewport.height <= (length(value, viewport) orelse return false);
    if (std.ascii.endsWithIgnoreCase(name, "device-pixel-ratio") or std.ascii.endsWithIgnoreCase(name, "resolution")) {
        const digits = std.mem.findNone(u8, value, "0123456789.") orelse value.len;
        var wanted = std.fmt.parseFloat(f32, value[0..digits]) catch return false;
        if (eql(value[digits..], "dpi")) wanted /= 96;
        if (std.ascii.findIgnoreCase(name, "min-") != null) return 1 >= wanted;
        if (std.ascii.findIgnoreCase(name, "max-") != null) return 1 <= wanted;
        return wanted == 1;
    }
    if (eql(name, "prefers-color-scheme")) return eql(value, "light");
    if (eql(name, "prefers-reduced-motion")) return eql(value, "reduce");
    if (eql(name, "hover") or eql(name, "any-hover")) return eql(value, "hover");
    if (eql(name, "pointer") or eql(name, "any-pointer")) return eql(value, "fine");
    if (eql(name, "orientation")) return eql(value, if (viewport.width >= viewport.height) "landscape" else "portrait");
    return false;
}

fn range(text: []const u8, viewport: Viewport) bool {
    var pos: usize = 0;
    var left = operand(text, &pos, viewport) orelse return false;
    while (pos < text.len) {
        const op = text[pos];
        pos += 1;
        const inclusive = op == '=' or (pos < text.len and text[pos] == '=');
        if (inclusive and op != '=') pos += 1;
        const right = operand(text, &pos, viewport) orelse return false;
        const ok = switch (op) {
            '<' => left < right,
            '>' => left > right,
            else => false,
        };
        if (!ok and !(inclusive and left == right)) return false;
        left = right;
    }
    return true;
}

fn operand(text: []const u8, pos: *usize, viewport: Viewport) ?f32 {
    const end = std.mem.findAnyPos(u8, text, pos.*, "<>=") orelse text.len;
    const part = parser.trim(text[pos.*..end]);
    pos.* = end;
    if (std.ascii.eqlIgnoreCase(part, "width") or std.ascii.eqlIgnoreCase(part, "inline-size")) return viewport.width;
    if (std.ascii.eqlIgnoreCase(part, "height")) return viewport.height;
    return length(part, viewport);
}

fn length(text: []const u8, viewport: Viewport) ?f32 {
    const l = values.parseLength(text, .{ .em = 16, .rem = 16, .viewport = viewport }) orelse return null;
    return l.value.px;
}

test matches {
    const v: Viewport = .{ .width = 800, .height = 600 };
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "screen", true },                                       .{ "print", false },
        .{ "print, all", true },                                   .{ "not print", true },
        .{ "only screen and (min-width: 50em)", true },            .{ "(min-width:801px)", false },
        .{ "(width >= 800px)", true },                             .{ "(400px < width < 800px)", false },
        .{ "(prefers-color-scheme: dark)", false },                .{ "not all and (min-width: 1px)", false },
        .{ "(max-width: 1px) or (orientation: landscape)", true }, .{ "", true },
        .{ "(-webkit-min-device-pixel-ratio: 0)", true },          .{ "(min-resolution: 192dpi)", false },
    }) |case| {
        std.testing.expectEqual(case[1], matches(case[0], v)) catch |err| {
            std.debug.print("media: {s}\n", .{case[0]});
            return err;
        };
    }
}
