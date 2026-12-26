const std = @import("std");
const String = @import("string.zig").String;

pub fn format(buffer: *[128]u8, d: f64) []const u8 {
    if (d != d) return "NaN";
    if (d == 0) return "0";
    if (std.math.isInf(d)) return if (d < 0) "-Infinity" else "Infinity";
    if (@abs(d) < 1e15 and @trunc(d) == d) return formatInt(buffer[0..max_int_digits], @intFromFloat(d));
    var digit_buffer: [64]u8 = undefined;
    const digits, const exponent = shortest(&digit_buffer, @abs(d));
    var w: std.Io.Writer = .fixed(buffer);
    if (d < 0) w.writeByte('-') catch unreachable;
    writeDigits(&w, digits, exponent) catch unreachable;
    return w.buffered();
}

pub const max_int_digits = 20;

pub fn formatInt(buffer: *[max_int_digits]u8, i: i64) []const u8 {
    var rest = @abs(i);
    var at: usize = buffer.len;
    while (rest >= 100) : (rest /= 100) {
        at -= 2;
        buffer[at..][0..2].* = std.fmt.digits2(@intCast(rest % 100));
    }
    if (rest >= 10) {
        at -= 2;
        buffer[at..][0..2].* = std.fmt.digits2(@intCast(rest));
    } else {
        at -= 1;
        buffer[at] = '0' + @as(u8, @intCast(rest));
    }
    if (i < 0) {
        at -= 1;
        buffer[at] = '-';
    }
    return buffer[at..];
}

fn writeDigits(w: *std.Io.Writer, digits: []const u8, n: i32) !void {
    const k: i32 = @intCast(digits.len);
    if (k <= n and n <= 21) {
        try w.writeAll(digits);
        try w.splatByteAll('0', @intCast(n - k));
    } else if (0 < n and n <= 21) {
        try w.print("{s}.{s}", .{ digits[0..@intCast(n)], digits[@intCast(n)..] });
    } else if (-6 < n and n <= 0) {
        try w.writeAll("0.");
        try w.splatByteAll('0', @intCast(-n));
        try w.writeAll(digits);
    } else {
        try w.writeByte(digits[0]);
        if (k > 1) try w.print(".{s}", .{digits[1..]});
        try w.print("e{c}{d}", .{ @as(u8, if (n - 1 < 0) '-' else '+'), @abs(n - 1) });
    }
}

pub fn shortest(buffer: *[64]u8, d: f64) struct { []const u8, i32 } {
    var text: [64]u8 = undefined;
    const s = std.fmt.float.render(&text, d, .{ .mode = .scientific }) catch unreachable;
    const e = std.mem.findScalar(u8, s, 'e').?;
    var n: usize = 0;
    for (s[0..e]) |c| if (c != '.') {
        buffer[n] = c;
        n += 1;
    };
    while (n > 1 and buffer[n - 1] == '0') n -= 1;
    return .{ buffer[0..n], (std.fmt.parseInt(i32, s[e + 1 ..], 10) catch unreachable) + 1 };
}

pub fn toRadix(gpa: std.mem.Allocator, value: f64, radix: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    const r: f64 = @floatFromInt(radix);
    const d = @abs(value);
    var whole = @floor(d);
    var fraction = d - whole;
    if (whole == 0) try out.append(gpa, '0');
    while (whole > 0) {
        const digit = @mod(whole, r);
        try out.append(gpa, digits[@intFromFloat(digit)]);
        whole = @floor((whole - digit) / r);
    }
    if (value < 0) try out.append(gpa, '-');
    std.mem.reverse(u8, out.items);
    if (fraction > 0) {
        try out.append(gpa, '.');
        var delta = @max(0.5 * (std.math.nextAfter(f64, d, std.math.inf(f64)) - d), std.math.floatTrueMin(f64));
        while (true) {
            fraction *= r;
            delta *= r;
            const digit: usize = @intFromFloat(fraction);
            try out.append(gpa, digits[digit]);
            fraction -= @floatFromInt(digit);
            if (fraction > 0.5 or (fraction == 0.5 and digit & 1 == 1)) if (fraction + delta > 1) {
                while (true) {
                    const last = out.pop().?;
                    if (last == '.') {
                        try out.append(gpa, '.');
                        break;
                    }
                    const v: usize = if (last <= '9') last - '0' else last - 'a' + 10;
                    if (v + 1 < radix) {
                        try out.append(gpa, digits[v + 1]);
                        break;
                    }
                }
                break;
            };
            if (fraction < delta) break;
        }
    }
    return out.toOwnedSlice(gpa);
}

pub fn isSpace(c: u16) bool {
    return switch (c) {
        9...13, ' ', 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

pub fn trim(text: String.Slice, start: bool, end: bool) String.Slice {
    var a: usize = 0;
    var b = text.len();
    if (start) while (a < b and isSpace(text.at(a))) : (a += 1) {};
    if (end) while (b > a and isSpace(text.at(b - 1))) : (b -= 1) {};
    return text.sub(a, b);
}

pub fn parse(text: String.Slice) f64 {
    const t = trim(text, true, true);
    if (t.len() == 0) return 0;
    if (t.len() < 10) {
        var small: u32 = 0;
        for (0..t.len()) |i| {
            const c = t.at(i);
            if (c < '0' or c > '9') break;
            small = small * 10 + (c - '0');
        } else return @floatFromInt(small);
    }
    var buffer: [1100]u8 = undefined;
    const n = @min(t.len(), buffer.len);
    for (0..n) |i| {
        if (t.at(i) > 0x7F) return std.math.nan(f64);
        buffer[i] = @intCast(t.at(i));
    }
    const s = buffer[0..n];
    if (n > 2 and s[0] == '0') {
        const base: u8 = switch (s[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (base != 0) {
            for (s[2..]) |c| _ = std.fmt.charToDigit(c, base) catch return std.math.nan(f64);
            return @import("Lexer.zig").parseRadix(s[2..], base);
        }
    }
    const end = decimalPrefix(s);
    if (end == 0 or end != n) return std.math.nan(f64);
    return decimal(s);
}

fn decimal(s: []const u8) f64 {
    const unsigned = std.mem.trimStart(u8, s, "+-");
    const v = if (std.mem.eql(u8, unsigned, "Infinity")) std.math.inf(f64) else std.fmt.parseFloat(f64, unsigned) catch return std.math.nan(f64);
    return if (s[0] == '-') -v else v;
}

fn decimalPrefix(s: []const u8) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    if (std.mem.startsWith(u8, s[i..], "Infinity")) return i + 8;
    const start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var digits = i - start;
    if (i < s.len and s[i] == '.') {
        const dot = i;
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        digits += i - dot - 1;
    }
    if (digits == 0) return 0;
    if (i < s.len and s[i] | 0x20 == 'e') {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
        }
    }
    return i;
}

pub fn parsePrefix(text: String.Slice) f64 {
    const t = trim(text, true, false);
    var buffer: [1100]u8 = undefined;
    var n: usize = 0;
    while (n < t.len() and n < buffer.len and t.at(n) < 0x80) : (n += 1) buffer[n] = @intCast(t.at(n));
    const end = decimalPrefix(buffer[0..n]);
    return if (end == 0) std.math.nan(f64) else decimal(buffer[0..end]);
}

pub fn toInt32(d: f64) i32 {
    if (@abs(d) < 2147483648) return @intFromFloat(d);
    if (!std.math.isFinite(d)) return 0;
    const m = @mod(@trunc(d), 4294967296);
    return @bitCast(@as(u32, @intFromFloat(m)));
}

test format {
    var b: [128]u8 = undefined;
    const cases = .{
        .{ 1.5, "1.5" },       .{ 100.0, "100" },                                      .{ 1e21, "1e+21" },        .{ 123456789012345680000.0, "123456789012345680000" },
        .{ 1e-7, "1e-7" },     .{ 0.000001, "0.000001" },                              .{ -1.25e-9, "-1.25e-9" }, .{ 0.30000000000000004, "0.30000000000000004" },
        .{ 5e-324, "5e-324" }, .{ 1.7976931348623157e308, "1.7976931348623157e+308" },
    };
    inline for (cases) |c| try std.testing.expectEqualStrings(c[1], format(&b, c[0]));
}

test parse {
    const f = struct {
        fn f(s: []const u8) f64 {
            return parse(.{ .narrow = s });
        }
    }.f;
    try std.testing.expectEqual(@as(f64, 12), f(" 12\n"));
    try std.testing.expectEqual(@as(f64, -0.5), f("-.5"));
    try std.testing.expectEqual(@as(f64, 255), f("0xff"));
    try std.testing.expectEqual(@as(f64, 5), f("5."));
    try std.testing.expect(std.math.isNan(f("1px")) and std.math.isNan(f("0x")) and std.math.isNan(f("1_0")) and std.math.isNan(f(".")));
    try std.testing.expectEqual(@as(f64, 1.5), parsePrefix(.{ .narrow = " 1.5px" }));
    try std.testing.expectEqual(@as(i32, -1), toInt32(4294967295));
}

test formatInt {
    var buffer: [max_int_digits]u8 = undefined;
    var expected: [max_int_digits]u8 = undefined;
    for ([_]i64{ 0, 7, 10, 99, 100, 101, 1000, 12345, -1, -10, -100, -2147483648, 2147483647, std.math.maxInt(i64), std.math.minInt(i64) }) |i|
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}", .{i}), formatInt(&buffer, i));
}
