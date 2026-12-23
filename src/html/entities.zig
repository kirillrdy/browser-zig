//! Named character references, from the WHATWG table in entities.txt.
//! Each line is `name[;] codepoint [codepoint]`, sorted by byte value.

const std = @import("std");

const table = @embedFile("entities.txt");

pub const Match = struct {
    /// Bytes of the name consumed, including any trailing semicolon.
    len: usize,
    codepoints: [2]u21,

    pub fn slice(m: *const Match) []const u21 {
        return m.codepoints[0..if (m.codepoints[1] == 0) 1 else 2];
    }
};

const max_name_len = 32;

/// Finds the longest entity name that prefixes `text` (the input after `&`).
pub fn longestMatch(text: []const u8) ?Match {
    var end: usize = 0;
    while (end < text.len and end < max_name_len and std.ascii.isAlphanumeric(text[end])) end += 1;
    if (end < text.len and text[end] == ';') end += 1;
    while (end > 0) : (end -= 1) {
        if (lookup(text[0..end])) |cps| return .{ .len = end, .codepoints = cps };
    }
    return null;
}

fn lookup(name: []const u8) ?[2]u21 {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const start = if (std.mem.findScalarLast(u8, table[lo..mid], '\n')) |i| lo + i + 1 else lo;
        const end = std.mem.findScalarPos(u8, table, start, '\n') orelse table.len;
        const entry, const values = std.mem.cutScalar(u8, table[start..end], ' ').?;
        switch (std.mem.order(u8, name, entry)) {
            .lt => hi = start,
            .gt => lo = end + 1,
            .eq => {
                var it = std.mem.splitScalar(u8, values, ' ');
                const first = std.fmt.parseInt(u21, it.next().?, 10) catch unreachable;
                const second = if (it.next()) |s| std.fmt.parseInt(u21, s, 10) catch unreachable else 0;
                return .{ first, second };
            },
        }
    }
    return null;
}

test longestMatch {
    try std.testing.expectEqual('&', longestMatch("amp;x").?.codepoints[0]);
    try std.testing.expectEqual(4, longestMatch("notit;").?.len + 1);
    try std.testing.expectEqual(0x2209, longestMatch("notin;").?.codepoints[0]);
    try std.testing.expectEqual(null, longestMatch("bogus;"));
    // First and last lines of the table, and a two-codepoint entry.
    try std.testing.expectEqual(198, longestMatch("AElig").?.codepoints[0]);
    try std.testing.expectEqual(8204, longestMatch("zwnj;").?.codepoints[0]);
    try std.testing.expectEqual(2, longestMatch("NotEqualTilde;").?.slice().len);
}
