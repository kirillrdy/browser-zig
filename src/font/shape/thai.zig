//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Buffer = @import("Buffer.zig");
const Shaper = @import("Shaper.zig");
const Run = Shaper.Run;

fn isAboveMark(cp: u32) bool {
    return switch (cp & ~@as(u32, 0x80)) {
        0xE31, 0xE34...0xE37, 0xE3B, 0xE47...0xE4E => true,
        else => false,
    };
}

pub fn prepare(r: *Run) Buffer.Error!void {
    const b = r.b;
    b.clearOutput();
    while (b.at < b.len()) {
        const cp = b.cur().code;
        if (cp & ~@as(u32, 0x80) != 0xE33) {
            try b.next();
            continue;
        }
        var mark = b.cur().*;
        mark.code = cp - 0xE33 + 0xE4D;
        mark.character.continuation = true;
        mark.setCategory(.Mn);
        try b.output(mark);
        try b.replace(1, &.{cp - 1});
        if (b.failed) break;
        const out = b.out.items;
        const end = out.len;
        var start = end - 2;
        while (start > 0 and isAboveMark(out[start - 1].code)) start -= 1;
        if (start + 2 < end) {
            b.mergeOut(start, end);
            std.mem.rotate(Buffer.Info, out[start .. end - 1], end - 2 - start);
        }
        if (start > 0) b.mergeOut(start - 1, end);
    }
    try b.sync();
    if (r.plan.script == .thai and !r.plan.found[0]) shapeWithPrivateUse(r);
}

const Action = enum { keep, down, left, down_left, no_descender };

const Consonant = enum(u8) { plain, ascending, removable, descending, other };

fn consonantOf(cp: u32) Consonant {
    return switch (cp) {
        0xE1B, 0xE1D, 0xE1F => .ascending,
        0xE0D, 0xE10 => .removable,
        0xE0E, 0xE0F => .descending,
        0xE01...0xE0C, 0xE11...0xE1A, 0xE1C, 0xE1E, 0xE20...0xE2E => .plain,
        else => .other,
    };
}

const above = [4][3]struct { Action, u8 }{
    .{ .{ .keep, 3 }, .{ .keep, 0 }, .{ .down, 3 } },
    .{ .{ .left, 2 }, .{ .keep, 1 }, .{ .down_left, 2 } },
    .{ .{ .keep, 3 }, .{ .keep, 2 }, .{ .left, 3 } },
    .{ .{ .keep, 3 }, .{ .keep, 3 }, .{ .keep, 3 } },
};

const below = [3][3]struct { Action, u8 }{
    .{ .{ .keep, 0 }, .{ .keep, 2 }, .{ .keep, 0 } },
    .{ .{ .keep, 1 }, .{ .no_descender, 2 }, .{ .keep, 1 } },
    .{ .{ .keep, 2 }, .{ .down, 2 }, .{ .keep, 2 } },
};

fn markOf(cp: u32) ?u8 {
    return switch (cp) {
        0xE31, 0xE34...0xE37, 0xE47, 0xE4D, 0xE4E => 0,
        0xE38...0xE3A => 1,
        0xE48...0xE4C => 2,
        else => null,
    };
}

fn privateUse(cp: u32, action: Action) ?[2]u32 {
    return switch (action) {
        .keep => null,
        .down => switch (cp) {
            0xE48...0xE4C => .{ cp - 0xE48 + 0xF70A, (cp - 0xE48) * 3 + 0xF88B },
            0xE38...0xE3A => .{ cp - 0xE38 + 0xF718, cp - 0xE38 + 0xF89B },
            else => null,
        },
        .down_left => switch (cp) {
            0xE48...0xE4C => .{ cp - 0xE48 + 0xF705, (cp - 0xE48) * 3 + 0xF88C },
            else => null,
        },
        .left => switch (cp) {
            0xE48...0xE4C => .{ cp - 0xE48 + 0xF713, (cp - 0xE48) * 3 + 0xF88A },
            0xE31 => .{ 0xF710, 0xF884 },
            0xE34...0xE37 => .{ cp - 0xE34 + 0xF701, cp - 0xE34 + 0xF885 },
            0xE47 => .{ 0xF712, 0xF889 },
            0xE4D => .{ 0xF711, 0xF899 },
            else => null,
        },
        .no_descender => switch (cp) {
            0xE0D => .{ 0xF70F, 0xF89A },
            0xE10 => .{ 0xF700, 0xF89E },
            else => null,
        },
    };
}

fn shapeWithPrivateUse(r: *Run) void {
    const info = r.b.info.items;
    var top: u8 = 3;
    var bottom: u8 = 2;
    var base: usize = 0;
    for (info, 0..) |*i, at| {
        const mark = markOf(i.code) orelse {
            const c = consonantOf(i.code);
            top = switch (c) {
                .plain, .removable, .descending => 0,
                .ascending => 1,
                .other => 3,
            };
            bottom = switch (c) {
                .plain, .ascending => 0,
                .removable => 1,
                .descending, .other => 2,
            };
            base = at;
            continue;
        };
        const up = above[top][mark];
        const down = below[bottom][mark];
        top = up[1];
        bottom = down[1];
        const action = if (up[0] != .keep) up[0] else down[0];
        const to = if (action == .no_descender) &info[base] else i;
        const choices = privateUse(to.code, action) orelse continue;
        for (choices) |c| if (r.font.glyph(c) != null) {
            to.code = c;
            break;
        };
    }
}
