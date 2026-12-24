pub const esc = 1;
pub const backspace = 14;
pub const tab = 15;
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
pub const button_right = 0x111;
pub const button_middle = 0x112;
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

pub const Info = struct { key: []const u8, code: []const u8, key_code: u32, text: ?u32 = null };

const Named = struct { u32, []const u8, []const u8, u32 };
const named = [_]Named{
    .{ esc, "Escape", "Escape", 27 },
    .{ backspace, "Backspace", "Backspace", 8 },
    .{ tab, "Tab", "Tab", 9 },
    .{ home, "Home", "Home", 36 },
    .{ end, "End", "End", 35 },
    .{ page_up, "PageUp", "PageUp", 33 },
    .{ page_down, "PageDown", "PageDown", 34 },
    .{ up, "ArrowUp", "ArrowUp", 38 },
    .{ down, "ArrowDown", "ArrowDown", 40 },
    .{ left, "ArrowLeft", "ArrowLeft", 37 },
    .{ right, "ArrowRight", "ArrowRight", 39 },
    .{ delete, "Delete", "Delete", 46 },
    .{ 110, "Insert", "Insert", 45 },
    .{ 42, "Shift", "ShiftLeft", 16 },
    .{ 54, "Shift", "ShiftRight", 16 },
    .{ 29, "Control", "ControlLeft", 17 },
    .{ 97, "Control", "ControlRight", 17 },
    .{ 56, "Alt", "AltLeft", 18 },
    .{ 100, "Alt", "AltRight", 18 },
    .{ 58, "CapsLock", "CapsLock", 20 },
};

const punctuation = "-=[];'`\\,./";
const punctuation_names = [_][]const u8{ "Minus", "Equal", "BracketLeft", "BracketRight", "Semicolon", "Quote", "Backquote", "Backslash", "Comma", "Period", "Slash" };
const punctuation_codes = [_]u32{ 189, 187, 219, 221, 186, 222, 192, 220, 188, 190, 191 };

const letters = "KeyAKeyBKeyCKeyDKeyEKeyFKeyGKeyHKeyIKeyJKeyKKeyLKeyMKeyNKeyOKeyPKeyQKeyRKeySKeyTKeyUKeyVKeyWKeyXKeyYKeyZ";
const digits = "Digit0Digit1Digit2Digit3Digit4Digit5Digit6Digit7Digit8Digit9";
const pad = "Numpad0Numpad1Numpad2Numpad3Numpad4Numpad5Numpad6Numpad7Numpad8Numpad9";
const singles = blk: {
    var out: [128]u8 = undefined;
    for (&out, 0..) |*c, i| c.* = i;
    break :blk out;
};
const function_keys = [_][]const u8{ "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10" };

pub fn describe(code: u32, shift: bool) ?Info {
    if (code == enter or code == keypad_enter) return .{ .key = "Enter", .code = if (code == enter) "Enter" else "NumpadEnter", .key_code = 13, .text = 13 };
    for (named) |n| if (n[0] == code) return .{ .key = n[1], .code = n[2], .key_code = n[3] };
    if (code >= 59 and code <= 68) return .{ .key = function_keys[code - 59], .code = function_keys[code - 59], .key_code = 112 + code - 59 };
    const c = character(code, shift) orelse return null;
    const base = character(code, false).?;
    const key = singles[c..][0..1];
    if (code >= 71) {
        if (base >= '0' and base <= '9') return .{ .key = key, .code = pad[@as(usize, base - '0') * 7 ..][0..7], .key_code = 96 + @as(u32, base - '0'), .text = c };
        const is_minus = base == '-';
        const is_plus = base == '+';
        return .{ .key = key, .code = if (is_minus) "NumpadSubtract" else if (is_plus) "NumpadAdd" else "NumpadDecimal", .key_code = if (is_minus) 109 else if (is_plus) 107 else 110, .text = c };
    }
    if (base == ' ') return .{ .key = " ", .code = "Space", .key_code = 32, .text = 32 };
    if (base >= 'a' and base <= 'z') return .{ .key = key, .code = letters[@as(usize, base - 'a') * 4 ..][0..4], .key_code = base - 32, .text = c };
    if (base >= '0' and base <= '9') return .{ .key = key, .code = digits[@as(usize, base - '0') * 6 ..][0..6], .key_code = base, .text = c };
    for (punctuation, punctuation_names, punctuation_codes) |p, name, number| if (p == base) return .{ .key = key, .code = name, .key_code = number, .text = c };
    return null;
}

test describe {
    const std = @import("std");
    const a = describe(30, true).?;
    try std.testing.expectEqualStrings("A", a.key);
    try std.testing.expectEqualStrings("KeyA", a.code);
    try std.testing.expectEqual(65, a.key_code);
    try std.testing.expectEqualStrings("Slash", describe(53, true).?.code);
    try std.testing.expectEqualStrings("Digit1", describe(2, false).?.code);
    try std.testing.expectEqual(13, describe(enter, false).?.text);
}
