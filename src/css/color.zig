const std = @import("std");
const trim = @import("parser.zig").trim;

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255 };
    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn rgb(value: u24) Color {
        return .{ .r = @intCast(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
    }

    pub fn inverted(c: Color) Color {
        return .{ .r = 255 - c.r, .g = 255 - c.g, .b = 255 - c.b, .a = c.a };
    }
};

/// Parses a CSS color, except `currentcolor`, which callers must handle.
pub fn parse(text: []const u8) ?Color {
    if (text.len == 0) return null;
    if (text[0] == '#') return parseHex(text[1..]);
    if (std.mem.findScalar(u8, text, '(')) |open| {
        if (text[text.len - 1] != ')') return null;
        return parseFunction(text[0..open], text[open + 1 .. text.len - 1]);
    }
    if (std.ascii.eqlIgnoreCase(text, "transparent")) return .transparent;
    var buf: [24]u8 = undefined;
    if (text.len > buf.len) return null;
    return .rgb(named.get(std.ascii.lowerString(&buf, text)) orelse return null);
}

fn parseHex(hex: []const u8) ?Color {
    var d: [8]u8 = undefined;
    if (hex.len > 8) return null;
    for (hex, 0..) |c, i| d[i] = std.fmt.charToDigit(c, 16) catch return null;
    return switch (hex.len) {
        3, 4 => .{ .r = d[0] * 17, .g = d[1] * 17, .b = d[2] * 17, .a = if (hex.len == 4) d[3] * 17 else 255 },
        6, 8 => .{
            .r = d[0] * 16 + d[1],
            .g = d[2] * 16 + d[3],
            .b = d[4] * 16 + d[5],
            .a = if (hex.len == 8) d[6] * 16 + d[7] else 255,
        },
        else => null,
    };
}

fn parseFunction(name: []const u8, arguments: []const u8) ?Color {
    const is_hsl = std.ascii.startsWithIgnoreCase(name, "hsl");
    if (!is_hsl and !std.ascii.startsWithIgnoreCase(name, "rgb")) return null;
    if (name.len > 4) return null;
    var parts: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, arguments, " ,/\t\r\n");
    while (it.next()) |p| : (n += 1) {
        if (n == 4) return null;
        parts[n] = p;
    }
    if (n < 3) return null;
    const alpha = if (n == 4) component(parts[3], 1) orelse return null else 1;
    const a = toByte(alpha * 255);
    if (!is_hsl) return .{
        .r = toByte(component(parts[0], 255) orelse return null),
        .g = toByte(component(parts[1], 255) orelse return null),
        .b = toByte(component(parts[2], 255) orelse return null),
        .a = a,
    };
    const hue_text = if (std.ascii.endsWithIgnoreCase(parts[0], "deg")) parts[0][0 .. parts[0].len - 3] else parts[0];
    const h = @mod(component(hue_text, 360) orelse return null, 360) / 30;
    const s = std.math.clamp(component(parts[1], 1) orelse return null, 0, 1);
    const l = std.math.clamp(component(parts[2], 1) orelse return null, 0, 1);
    const chroma = s * @min(l, 1 - l);
    var out: [3]u8 = undefined;
    for (&out, [_]f32{ 0, 8, 4 }) |*channel, offset| {
        const k = @mod(offset + h, 12);
        channel.* = toByte(255 * (l - chroma * std.math.clamp(@min(k - 3, 9 - k), -1, 1)));
    }
    return .{ .r = out[0], .g = out[1], .b = out[2], .a = a };
}

/// A number, or a percentage of `full`.
fn component(text: []const u8, full: f32) ?f32 {
    if (std.ascii.eqlIgnoreCase(text, "none")) return 0;
    const percent = std.mem.endsWith(u8, text, "%");
    const v = std.fmt.parseFloat(f32, if (percent) text[0 .. text.len - 1] else text) catch return null;
    if (!std.math.isFinite(v)) return null;
    return if (percent) v / 100 * full else v;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

const named: std.StaticStringMap(u24) = .initComptime(.{
    .{ "aliceblue", 0xf0f8ff },         .{ "antiquewhite", 0xfaebd7 },         .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },        .{ "azure", 0xf0ffff },                .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },            .{ "black", 0x000000 },                .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },              .{ "blueviolet", 0x8a2be2 },           .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },         .{ "cadetblue", 0x5f9ea0 },            .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },         .{ "coral", 0xff7f50 },                .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },          .{ "crimson", 0xdc143c },              .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },          .{ "darkcyan", 0x008b8b },             .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },          .{ "darkgreen", 0x006400 },            .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },         .{ "darkmagenta", 0x8b008b },          .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },        .{ "darkorchid", 0x9932cc },           .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },        .{ "darkseagreen", 0x8fbc8f },         .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },     .{ "darkslategrey", 0x2f4f4f },        .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },        .{ "deeppink", 0xff1493 },             .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },           .{ "dimgrey", 0x696969 },              .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },         .{ "floralwhite", 0xfffaf0 },          .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },           .{ "gainsboro", 0xdcdcdc },            .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },              .{ "goldenrod", 0xdaa520 },            .{ "gray", 0x808080 },
    .{ "green", 0x008000 },             .{ "greenyellow", 0xadff2f },          .{ "grey", 0x808080 },
    .{ "honeydew", 0xf0fff0 },          .{ "hotpink", 0xff69b4 },              .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },            .{ "ivory", 0xfffff0 },                .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },          .{ "lavenderblush", 0xfff0f5 },        .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },      .{ "lightblue", 0xadd8e6 },            .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },         .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },        .{ "lightgrey", 0xd3d3d3 },            .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },       .{ "lightseagreen", 0x20b2aa },        .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },    .{ "lightslategrey", 0x778899 },       .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },       .{ "lime", 0x00ff00 },                 .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },             .{ "magenta", 0xff00ff },              .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },  .{ "mediumblue", 0x0000cd },           .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },      .{ "mediumseagreen", 0x3cb371 },       .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a }, .{ "mediumturquoise", 0x48d1cc },      .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },      .{ "mintcream", 0xf5fffa },            .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },          .{ "navajowhite", 0xffdead },          .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },           .{ "olive", 0x808000 },                .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },            .{ "orangered", 0xff4500 },            .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },     .{ "palegreen", 0x98fb98 },            .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },     .{ "papayawhip", 0xffefd5 },           .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },              .{ "pink", 0xffc0cb },                 .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },        .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },               .{ "rosybrown", 0xbc8f8f },            .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },       .{ "salmon", 0xfa8072 },               .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },          .{ "seashell", 0xfff5ee },             .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },            .{ "skyblue", 0x87ceeb },              .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },         .{ "slategrey", 0x708090 },            .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },       .{ "steelblue", 0x4682b4 },            .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },              .{ "thistle", 0xd8bfd8 },              .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },         .{ "violet", 0xee82ee },               .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },             .{ "whitesmoke", 0xf5f5f5 },           .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
});

test parse {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Color.rgb(0xff0088), parse("#F08").?);
    try expectEqual(Color{ .r = 1, .g = 2, .b = 3, .a = 4 }, parse("#01020304").?);
    try expectEqual(Color.rgb(0xff0000), parse("Red").?);
    try expectEqual(Color{ .r = 255, .g = 128, .b = 0, .a = 128 }, parse("rgb(100% 50% 0 / 50%)").?);
    try expectEqual(Color.rgb(0x00ff00), parse("hsl(120, 100%, 50%)").?);
    try expectEqual(Color.rgb(0x808080), parse("hsl(0deg 0% 50%)").?);
    try expectEqual(null, parse("#12"));
    try expectEqual(null, parse("rgb(1,2)"));
    try expectEqual(null, parse("nocolor"));
}
