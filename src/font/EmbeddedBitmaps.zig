//! Color glyphs stored as PNG files in the `CBLC` and `CBDT` tables, as used by
//! emoji fonts.

const std = @import("std");
const Table = @import("TrueType.zig").Table;

const EmbeddedBitmaps = @This();

locations: Table,
data: Table,

pub const Glyph = struct {
    png: []const u8,
    /// Font size the picture was made for, in pixels.
    ppem: f32,
    /// From the pen to the top left corner, in pixels at that size.
    left: f32,
    top: f32,
    advance: f32,
};

pub fn find(b: EmbeddedBitmaps, glyph: u16) ?Glyph {
    // Only the first strike. Fonts with PNG glyphs have no other in practice.
    const strike = b.locations.from(8);
    if (b.locations.u32At(4) == 0) return null;
    const subtables = b.locations.from(strike.u32At(0));
    const ppem = strike.u8At(45);
    if (ppem == 0) return null;
    for (0..@min(strike.u32At(8), 0xFFFF)) |i| {
        const range = subtables.from(i * 8);
        const first = range.u16At(0);
        if (glyph < first or glyph > range.u16At(2)) continue;
        const subtable = subtables.from(range.u32At(4));
        const at: usize = glyph - first;
        const start, const end = switch (subtable.u16At(0)) {
            1 => .{ subtable.u32At(8 + at * 4), subtable.u32At(12 + at * 4) },
            3 => .{ @as(u32, subtable.u16At(8 + at * 2)), @as(u32, subtable.u16At(10 + at * 2)) },
            else => return null,
        };
        if (end <= start) return null;
        const entry = b.data.from(@as(usize, subtable.u32At(4)) + start);
        // Small or big metrics, which start with the same fields.
        const header: usize = switch (subtable.u16At(2)) {
            17 => 5,
            18 => 8,
            else => return null,
        };
        const body = entry.from(header + 4).bytes;
        return .{
            .png = body[0..@min(entry.u32At(header), body.len)],
            .ppem = @floatFromInt(ppem),
            .left = @floatFromInt(@as(i8, @bitCast(entry.u8At(2)))),
            .top = @floatFromInt(@as(i8, @bitCast(entry.u8At(3)))),
            .advance = @floatFromInt(entry.u8At(4)),
        };
    }
    return null;
}
