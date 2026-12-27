const std = @import("std");
const unicode = @import("shape/unicode.zig");
const decode = @import("Library.zig").decode;

const max_length = 256;

fn joins(before: u32, after: u32, after_pictograph: bool, regionals: usize) bool {
    if (before == '\r' and after == '\n') return true;
    const a = unicode.breaking(before);
    const b = unicode.breaking(after);
    if (a == .cr or a == .lf or a == .control or b == .cr or b == .lf or b == .control) return false;
    if (b == .extend or b == .zwj or b == .spacing or a == .prepend) return true;
    if (a == .zwj and after_pictograph and unicode.isPictographic(after)) return true;
    if (a == .regional and b == .regional) return regionals % 2 == 1;
    return switch (a) {
        .l => b == .l or b == .v or b == .lv or b == .lvt,
        .lv, .v => b == .v or b == .t,
        .lvt, .t => b == .t,
        else => false,
    };
}

pub fn next(text: []const u8, start: usize) usize {
    var pos = start;
    if (pos >= text.len) return text.len;
    var before: u32 = decode(text, &pos);
    var pictograph = unicode.isPictographic(before);
    var regionals: usize = @intFromBool(unicode.breaking(before) == .regional);
    while (pos < text.len) {
        var end = pos;
        const after = decode(text, &end);
        if (!joins(before, after, pictograph, regionals)) return pos;
        const kind = unicode.breaking(after);
        if (kind != .extend and kind != .zwj) pictograph = unicode.isPictographic(after);
        regionals = if (kind == .regional) regionals + 1 else 0;
        before = after;
        pos = end;
    }
    return pos;
}

pub fn previous(text: []const u8, end: usize) usize {
    if (end == 0) return 0;
    var start = end -| 1;
    while (start > 0 and end - start < max_length and (text[start] >= 0x80 or text[start] == '\n')) start -= 1;
    while (start > 0 and text[start] & 0xC0 == 0x80) start -= 1;
    while (true) {
        const after = next(text, start);
        if (after >= end) return start;
        start = after;
    }
}

test "graphemes" {
    const text = "a\u{301}b\r\n\u{1F468}\u{200D}\u{1F469}\u{1F1FA}\u{1F1E6}\u{1F1EB}\u{1F1F7}\u{915}\u{93F}x";
    const ends = [_]usize{ 0, 3, 4, 6, 17, 25, 33, 39, 40 };
    for (ends[0 .. ends.len - 1], ends[1..]) |from, to| {
        try std.testing.expectEqual(to, next(text, from));
        try std.testing.expectEqual(from, previous(text, to));
    }
}
