const std = @import("std");
const ValType = @import("code.zig").ValType;

const Reader = @This();

bytes: []const u8,
at: usize = 0,
failure: *Failure,

pub const Error = error{ OutOfMemory, Invalid };

pub const Failure = struct {
    buffer: [256]u8 = undefined,
    message: []const u8 = "",
};

pub fn fail(r: *Reader, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    const f = r.failure;
    var w: std.Io.Writer = .fixed(&f.buffer);
    w.print(format, args) catch {};
    var tail: [24]u8 = undefined;
    const position = std.fmt.bufPrint(&tail, " @+{d}", .{r.at}) catch unreachable;
    const n = @min(w.end, f.buffer.len - position.len);
    @memcpy(f.buffer[n..][0..position.len], position);
    f.message = f.buffer[0 .. n + position.len];
    return error.Invalid;
}

pub fn byte(r: *Reader) Error!u8 {
    if (r.at >= r.bytes.len) return r.fail("expected 1 byte", .{});
    defer r.at += 1;
    return r.bytes[r.at];
}

pub fn take(r: *Reader, n: usize) Error![]const u8 {
    if (n > r.bytes.len - r.at) return r.fail("expected {d} bytes, fell off end", .{n});
    defer r.at += n;
    return r.bytes[r.at..][0..n];
}

pub fn fixed(r: *Reader, T: type) Error!T {
    return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
}

fn leb(r: *Reader, comptime signed: bool, comptime bits: u16) Error!@Int(if (signed) .signed else .unsigned, bits) {
    const last = (bits + 6) / 7 - 1;
    const used = bits - last * 7;
    var v: u64 = 0;
    for (0..last + 1) |i| {
        const b = try r.byte();
        const shift: u6 = @intCast(i * 7);
        v |= @as(u64, b & 0x7F) << shift;
        if (b & 0x80 != 0) continue;
        if (i == last) {
            const rest: u8 = if (signed) @as(u8, @bitCast(@as(i8, @bitCast(b << 1)) >> 1)) >> (used - 1) else b >> used;
            const fine = rest == 0 or signed and rest == @as(u8, 0xFF) >> (used - 1);
            if (!fine) return r.fail("extra bits in varint", .{});
        }
        if (signed and b & 0x40 != 0 and shift < 57) v |= ~@as(u64, 0) << (shift + 7);
        return if (signed) @truncate(@as(i64, @bitCast(v))) else @truncate(v);
    }
    return r.fail("invalid LEB128, length overflow", .{});
}

pub fn u32leb(r: *Reader) Error!u32 {
    if (r.at < r.bytes.len and r.bytes[r.at] < 0x80) {
        defer r.at += 1;
        return r.bytes[r.at];
    }
    return r.leb(false, 32);
}

pub fn i32leb(r: *Reader) Error!i32 {
    return r.leb(true, 32);
}

pub fn i33leb(r: *Reader) Error!i33 {
    return r.leb(true, 33);
}

pub fn i64leb(r: *Reader) Error!i64 {
    return r.leb(true, 64);
}

pub fn name(r: *Reader) Error![]const u8 {
    const text = try r.take(try r.u32leb());
    if (!std.unicode.utf8ValidateSlice(text)) return r.fail("invalid UTF-8 string", .{});
    return text;
}

pub fn valueType(r: *Reader) Error!ValType {
    const b = try r.byte();
    return switch (b) {
        0x6F, 0x70, 0x7C...0x7F => @fromBackingInt(@intCast(b)),
        0x7B => r.fail("SIMD is not supported", .{}),
        else => r.fail("invalid value type 0x{x}", .{b}),
    };
}

test Reader {
    var failure: Failure = .{};
    const expect = std.testing.expectEqual;
    var r: Reader = .{ .bytes = "\x7f\x80\x7f\xff\xff\xff\xff\x07\x80\x80\x80\x80\x78\xff\xff\xff\xff\x0f\xe5\x8e\x26", .failure = &failure };
    try expect(-1, try r.i32leb());
    try expect(-128, try r.i32leb());
    try expect(std.math.maxInt(i32), try r.i32leb());
    try expect(std.math.minInt(i32), try r.i32leb());
    try expect(std.math.maxInt(u32), try r.u32leb());
    try expect(624485, try r.u32leb());
    for ([_][]const u8{ "\xff\xff\xff\xff\x1f", "\x80\x80\x80\x80\x80\x00", "\x80" }) |bad| {
        r = .{ .bytes = bad, .failure = &failure };
        try std.testing.expectError(error.Invalid, r.u32leb());
    }
    r = .{ .bytes = "\xff\xff\xff\xff\x0f", .failure = &failure };
    try std.testing.expectError(error.Invalid, r.i32leb());
    r = .{ .bytes = "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x7f", .failure = &failure };
    try expect(std.math.minInt(i64), try r.i64leb());
}
