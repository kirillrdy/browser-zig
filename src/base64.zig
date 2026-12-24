const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn decode(arena: Allocator, text: []const u8) error{ OutOfMemory, InvalidBase64 }![]u8 {
    var kept: std.ArrayList(u8) = try .initCapacity(arena, text.len + 3);
    for (text) |c| switch (c) {
        ' ', '\t', '\n', '\r', '\x0c' => {},
        else => kept.appendAssumeCapacity(c),
    };
    if (kept.items.len % 4 == 0) {
        for (0..2) |_| if (std.mem.endsWith(u8, kept.items, "=")) {
            kept.items.len -= 1;
        };
    }
    if (kept.items.len % 4 == 1) return error.InvalidBase64;
    const len = kept.items.len * 3 / 4;
    while (kept.items.len % 4 != 0) kept.appendAssumeCapacity('A');
    const out = try arena.alloc(u8, kept.items.len / 4 * 3);
    std.base64.standard_no_pad.Decoder.decode(out, kept.items) catch return error.InvalidBase64;
    return out[0..len];
}

test decode {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "", "" },      .{ "YQ==", "a" },              .{ "YQ", "a" },      .{ "YWI=", "ab" },           .{ "YWJj", "abc" },
        .{ "YR==", "a" }, .{ " Y\tW\nJ\rj\x0c", "abc" }, .{ "Y Q = =", "a" }, .{ "+/+/", "\xfb\xff\xbf" },
    }) |t| try std.testing.expectEqualStrings(t[1], try decode(a, t[0]));
    for ([_][]const u8{ "Y", "YQ=", "=", "====", "YWJj=", "Y===", "Y=Q=", "YW-_", "YWJjZ", "\xff\xff" }) |t|
        try std.testing.expectError(error.InvalidBase64, decode(a, t));
}
