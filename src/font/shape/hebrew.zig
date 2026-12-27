//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Buffer = @import("Buffer.zig");

fn withDagesh(a: u32) ?u32 {
    return switch (a) {
        0x5D7, 0x5DD, 0x5DF, 0x5E2, 0x5E5 => null,
        0x5D0...0x5D6, 0x5D8...0x5DC, 0x5DE, 0x5E0, 0x5E1, 0x5E3, 0x5E4, 0x5E6...0x5EA => a - 0x5D0 + 0xFB30,
        0xFB2A => 0xFB2C,
        0xFB2B => 0xFB2D,
        else => null,
    };
}

pub fn compose(a: u32, b: u32) ?u32 {
    return switch (b) {
        0x5B4 => if (a == 0x5D9) 0xFB1D else null,
        0x5B7 => if (a == 0x5F2) 0xFB1F else if (a == 0x5D0) 0xFB2E else null,
        0x5B8 => if (a == 0x5D0) 0xFB2F else null,
        0x5B9 => if (a == 0x5D5) 0xFB4B else null,
        0x5BC => withDagesh(a),
        0x5BF => switch (a) {
            0x5D1 => 0xFB4C,
            0x5DB => 0xFB4D,
            0x5E4 => 0xFB4E,
            else => null,
        },
        0x5C1 => if (a == 0x5E9) 0xFB2A else if (a == 0xFB49) 0xFB2C else null,
        0x5C2 => if (a == 0x5E9) 0xFB2B else if (a == 0xFB49) 0xFB2D else null,
        else => null,
    };
}

pub fn reorderMarks(b: *Buffer, start: usize, end: usize) void {
    const info = b.info.items;
    var i = start + 2;
    while (i < end) : (i += 1) {
        const c0 = info[i - 2].combining();
        const c1 = info[i - 1].combining();
        const c2 = info[i].combining();
        if ((c0 != 20 and c0 != 21) or (c1 != 22 and c1 != 23) or (c2 != 25 and c2 != 220)) continue;
        b.mergeClusters(i - 1, i + 1);
        std.mem.swap(Buffer.Info, &info[i - 1], &info[i]);
        break;
    }
}
