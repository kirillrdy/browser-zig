//! Linux evdev key codes, and the characters they type on a US layout.
//! The compositor's keymap is ignored for now, so other layouts type as US.

pub const esc = 1;
pub const backspace = 14;
pub const enter = 28;
pub const space = 57;
pub const f5 = 63;
pub const keypad_enter = 96;
pub const home = 102;
pub const up = 103;
pub const page_up = 104;
pub const left = 105;
pub const right = 106;
pub const end = 107;
pub const down = 108;
pub const page_down = 109;
pub const delete = 111;

pub const button_left = 0x110;
pub const button_back = 0x113;
pub const button_forward = 0x114;

const Row = struct { first: u32, plain: []const u8, shifted: []const u8 };
const rows = [_]Row{
    .{ .first = 2, .plain = "1234567890-=", .shifted = "!@#$%^&*()_+" },
    .{ .first = 16, .plain = "qwertyuiop[]", .shifted = "QWERTYUIOP{}" },
    .{ .first = 30, .plain = "asdfghjkl;'`", .shifted = "ASDFGHJKL:\"~" },
    .{ .first = 43, .plain = "\\zxcvbnm,./", .shifted = "|ZXCVBNM<>?" },
    .{ .first = 57, .plain = " ", .shifted = " " },
    .{ .first = 71, .plain = "789-456+1230.", .shifted = "789-456+1230." },
};

pub fn character(code: u32, shift: bool) ?u8 {
    for (rows) |row| {
        if (code >= row.first and code < row.first + row.plain.len) {
            return (if (shift) row.shifted else row.plain)[code - row.first];
        }
    }
    return null;
}

test character {
    const expectEqual = @import("std").testing.expectEqual;
    try expectEqual('q', character(16, false));
    try expectEqual('?', character(53, true));
    try expectEqual('m', character(50, false));
    try expectEqual(null, character(enter, false));
}
