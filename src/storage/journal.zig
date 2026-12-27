const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum(u8) { put = 1, delete = 2, delete_prefix = 3 };

pub const Op = struct {
    kind: Kind = .put,
    key: []const u8,
    value: []const u8 = "",
    padding: u32 = 0,
};

pub const Error = error{ InvalidRecord, OutOfMemory };

pub const record_header = 12;
const op_header = 13;
const seed = 0x6273_6974_6501;

pub fn opSize(op: Op) usize {
    return op_header + op.key.len + op.value.len;
}

pub fn checksum(payload: []const u8) u64 {
    return std.hash.XxHash3.hash(seed ^ payload.len, payload);
}

pub fn encode(gpa: Allocator, ops: []const Op) error{ OutOfMemory, TooLarge }![]u8 {
    var size: usize = 0;
    for (ops) |op| size += opSize(op);
    if (size > std.math.maxInt(u32)) return error.TooLarge;
    const out = try gpa.alloc(u8, record_header + size);
    var at: usize = record_header;
    for (ops) |op| {
        out[at] = @backingInt(op.kind);
        std.mem.writeInt(u32, out[at + 1 ..][0..4], @intCast(op.key.len), .little);
        std.mem.writeInt(u32, out[at + 5 ..][0..4], @intCast(op.value.len), .little);
        std.mem.writeInt(u32, out[at + 9 ..][0..4], op.padding, .little);
        at += op_header;
        @memcpy(out[at..][0..op.key.len], op.key);
        at += op.key.len;
        @memcpy(out[at..][0..op.value.len], op.value);
        at += op.value.len;
    }
    std.mem.writeInt(u32, out[0..4], @intCast(size), .little);
    std.mem.writeInt(u64, out[4..12], checksum(out[record_header..]), .little);
    return out;
}

pub fn payloadLength(header: *const [record_header]u8) u32 {
    return std.mem.readInt(u32, header[0..4], .little);
}

pub fn isIntact(header: *const [record_header]u8, payload: []const u8) bool {
    return std.mem.readInt(u64, header[4..12], .little) == checksum(payload);
}

pub const Iterator = struct {
    payload: []const u8,
    at: usize = 0,

    pub fn next(it: *Iterator) error{InvalidRecord}!?Op {
        const rest = it.payload[it.at..];
        if (rest.len == 0) return null;
        if (rest.len < op_header) return error.InvalidRecord;
        const kind = std.enums.fromInt(Kind, rest[0]) orelse return error.InvalidRecord;
        const key_length = std.mem.readInt(u32, rest[1..5], .little);
        const value_length = std.mem.readInt(u32, rest[5..9], .little);
        if (@as(u64, key_length) + value_length > rest.len - op_header) return error.InvalidRecord;
        const key = rest[op_header..][0..key_length];
        const value = rest[op_header + key_length ..][0..value_length];
        it.at += op_header + key.len + value.len;
        return .{ .kind = kind, .key = key, .value = value, .padding = std.mem.readInt(u32, rest[9..13], .little) };
    }

    pub fn isValid(payload: []const u8) bool {
        var it: Iterator = .{ .payload = payload };
        while (it.next() catch return false) |_| {}
        return true;
    }
};

test "records survive a round trip and damage is noticed" {
    const gpa = std.testing.allocator;
    const ops = [_]Op{ .{ .key = "a", .value = "one" }, .{ .kind = .delete, .key = "b" }, .{ .kind = .delete_prefix, .key = "" }, .{ .key = "", .value = "", .padding = 7 } };
    const bytes = try encode(gpa, &ops);
    defer gpa.free(bytes);
    try std.testing.expect(isIntact(bytes[0..record_header], bytes[record_header..]));
    var it: Iterator = .{ .payload = bytes[record_header..] };
    for (ops) |op| {
        const got = (try it.next()).?;
        try std.testing.expectEqual(op.kind, got.kind);
        try std.testing.expectEqualStrings(op.key, got.key);
        try std.testing.expectEqualStrings(op.value, got.value);
        try std.testing.expectEqual(op.padding, got.padding);
    }
    try std.testing.expectEqual(null, try it.next());
    for (record_header..bytes.len) |i| {
        bytes[i] ^= 0x40;
        try std.testing.expect(!isIntact(bytes[0..record_header], bytes[record_header..]));
        _ = Iterator.isValid(bytes[record_header..]);
        bytes[i] ^= 0x40;
    }
}
