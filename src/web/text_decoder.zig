const std = @import("std");
const js = @import("../js/js.zig");
const encodings = @import("encodings.zig");
const b = @import("bind.zig");
const Allocator = std.mem.Allocator;
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;

const Encoding = enum(u8) {
    utf_8,
    utf_16le,
    utf_16be,
    x_user_defined,
    _,

    fn table(e: Encoding) *const [128]u16 {
        return &encodings.tables[@backingInt(e) - encodings.first_table];
    }
};

const Units = std.ArrayList(u16);

fn find(label: []const u8) ?Encoding {
    const trimmed = std.mem.trim(u8, label, " \t\n\r\x0c");
    var buffer: [32]u8 = undefined;
    if (trimmed.len > buffer.len) return null;
    return @fromBackingInt(encodings.labels.get(std.ascii.lowerString(&buffer, trimmed)) orelse return null);
}

fn utf8Length(lead: u8) usize {
    return switch (lead) {
        0xC2...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF4 => 4,
        else => 1,
    };
}

fn isUtf8Continuation(lead: u8, index: usize, byte: u8) bool {
    if (index > 1) return byte & 0xC0 == 0x80;
    return switch (lead) {
        0xE0 => byte >= 0xA0 and byte <= 0xBF,
        0xED => byte >= 0x80 and byte <= 0x9F,
        0xF0 => byte >= 0x90 and byte <= 0xBF,
        0xF4 => byte >= 0x80 and byte <= 0x8F,
        else => byte & 0xC0 == 0x80,
    };
}

fn validPrefix(bytes: []const u8) usize {
    const wanted = @min(utf8Length(bytes[0]), bytes.len);
    var n: usize = 1;
    while (n < wanted and isUtf8Continuation(bytes[0], n, bytes[n])) n += 1;
    return n;
}

fn appendScalar(a: Allocator, out: *Units, c: u21) Allocator.Error!void {
    if (c < 0x10000) return out.append(a, @intCast(c));
    try out.append(a, @intCast(0xD800 + ((c - 0x10000) >> 10)));
    try out.append(a, @intCast(0xDC00 + ((c - 0x10000) & 0x3FF)));
}

fn decodeUtf8(a: Allocator, out: *Units, bytes: []const u8) Allocator.Error!bool {
    var clean = true;
    var i: usize = 0;
    while (i < bytes.len) {
        const lead = bytes[i];
        if (lead < 0x80) {
            try out.append(a, lead);
            i += 1;
            continue;
        }
        const n = validPrefix(bytes[i..]);
        const wanted = utf8Length(lead);
        if (wanted > 1 and n == wanted) {
            try appendScalar(a, out, std.unicode.utf8Decode(bytes[i..][0..n]) catch unreachable);
        } else {
            clean = false;
            try out.append(a, 0xFFFD);
        }
        i += n;
    }
    return clean;
}

fn unitAt(bytes: []const u8, i: usize, endian: std.lang.Endian) u16 {
    return std.mem.readInt(u16, bytes[i..][0..2], endian);
}

fn decodeUtf16(a: Allocator, out: *Units, bytes: []const u8, endian: std.lang.Endian) Allocator.Error!bool {
    var clean = true;
    var i: usize = 0;
    try out.ensureUnusedCapacity(a, bytes.len / 2 + 1);
    while (i + 2 <= bytes.len) : (i += 2) {
        const c = unitAt(bytes, i, endian);
        const is_pair = c & 0xFC00 == 0xD800 and i + 4 <= bytes.len and unitAt(bytes, i + 2, endian) & 0xFC00 == 0xDC00;
        if (is_pair) {
            out.appendAssumeCapacity(c);
            i += 2;
            out.appendAssumeCapacity(unitAt(bytes, i, endian));
        } else if (c & 0xF800 == 0xD800) {
            clean = false;
            out.appendAssumeCapacity(0xFFFD);
        } else out.appendAssumeCapacity(c);
    }
    if (i < bytes.len) {
        clean = false;
        out.appendAssumeCapacity(0xFFFD);
    }
    return clean;
}

fn decodeSingle(a: Allocator, out: *Units, bytes: []const u8, encoding: Encoding) Allocator.Error!bool {
    var clean = true;
    for (bytes) |c| {
        const unit: u16 = if (c < 0x80) c else if (encoding == .x_user_defined) 0xF780 + @as(u16, c - 0x80) else encoding.table()[c - 0x80];
        if (unit == 0xFFFD) clean = false;
        try out.append(a, unit);
    }
    return clean;
}

fn decode(a: Allocator, out: *Units, bytes: []const u8, encoding: Encoding) Allocator.Error!bool {
    return switch (encoding) {
        .utf_8 => decodeUtf8(a, out, bytes),
        .utf_16le => decodeUtf16(a, out, bytes, .little),
        .utf_16be => decodeUtf16(a, out, bytes, .big),
        else => decodeSingle(a, out, bytes, encoding),
    };
}

fn unfinished(bytes: []const u8, encoding: Encoding) usize {
    switch (encoding) {
        .utf_8 => {
            for (1..4) |n| {
                if (n > bytes.len) break;
                const tail = bytes[bytes.len - n ..];
                if (tail[0] & 0xC0 == 0x80) continue;
                return if (n < utf8Length(tail[0]) and validPrefix(tail) == n) n else 0;
            }
            return 0;
        },
        .utf_16le, .utf_16be => {
            const odd = bytes.len % 2;
            if (bytes.len < 2) return odd;
            const last = unitAt(bytes, bytes.len - odd - 2, if (encoding == .utf_16le) .little else .big);
            return odd + @as(usize, if (last & 0xFC00 == 0xD800) 2 else 0);
        },
        else => return 0,
    }
}

fn hasMark(units: []const u16, encoding: Encoding) bool {
    return @backingInt(encoding) <= @backingInt(Encoding.utf_16be) and units.len > 0 and units[0] == 0xFEFF;
}

fn encodingOf(vm: *Vm, v: Value) Error!Encoding {
    const i = try vm.toUint32(v);
    if (i >= encodings.names.len) return vm.throwType("Unknown encoding", .{});
    return @fromBackingInt(@as(u8, @intCast(i)));
}

fn textEncoding(vm: *Vm, c: *const Call) Error!Value {
    const e = find(try b.argString(vm, c, 0)) orelse return .null;
    return .object(try vm.newArray(&.{ .int(@backingInt(e)), try b.atom(vm, encodings.names[@backingInt(e)]) }));
}

fn decodeText(vm: *Vm, c: *const Call) Error!Value {
    const a = b.scratch(vm);
    const encoding = try encodingOf(vm, c.arg(0));
    const held = js.typed_array.bytesOf(c.arg(1)) orelse &.{};
    const fresh = js.typed_array.bytesOf(c.arg(2)) orelse &.{};
    const is_streaming = c.arg(3).truthy();
    const is_fatal = c.arg(4).truthy();
    const drops_mark = c.arg(5).truthy();

    const bytes = if (held.len == 0) fresh else try std.mem.concat(a, u8, &.{ held, fresh });
    const kept = if (is_streaming) unfinished(bytes, encoding) else 0;
    const tail = bytes[bytes.len - kept ..];
    var units: Units = .empty;
    const clean = try decode(a, &units, bytes[0 .. bytes.len - kept], encoding);
    if (!clean and is_fatal) return vm.throwType("Failed to execute 'decode' on 'TextDecoder': The encoded data was not valid.", .{});
    const text = units.items[if (drops_mark and hasMark(units.items, encoding)) 1 else 0..];

    const rest = try js.typed_array.newArray(vm, .uint8, @intCast(tail.len));
    if (tail.len > 0) @memcpy(js.typed_array.bytesOf(.object(rest)).?[0..tail.len], tail);
    return .object(try vm.newArray(&.{ try vm.newStringSlice(.{ .wide = text }), .object(rest), .boolean(units.items.len > 0) }));
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "textEncoding", .{}, textEncoding },
    .{ "decodeText", .{}, decodeText },
};
