const std = @import("std");
const Allocator = std.mem.Allocator;
const brotli = @import("../brotli.zig");
const Table = @import("TrueType.zig").Table;

pub const Error = error{ InvalidFont, OutOfMemory };

const max_size = 48 << 20;

const known = "cmapheadhheahmtxmaxpnameOS/2postcvt fpgmglyflocaprepCFF VORGEBDTEBLCgasphdmxkernLTSHPCLTVDMXvheavmtxBASEGDEFGPOSGSUBEBSCJSTFMATHCBDTCBLCCOLRCPALSVG sbixacntavarbdatblocbslncvarfdscfeatfmtxfvargvarhstyjustlcarmortmorxopbdproptrakZapfSilfGlatGlocFeatSill";

const Part = struct { tag: [4]u8, bytes: []const u8 };

pub fn unpack(a: Allocator, data: []const u8) Error![]const u8 {
    const t: Table = .{ .bytes = data };
    return switch (t.u32At(0)) {
        0x774F4646 => unpackFirst(a, t),
        0x774F4632 => unpackSecond(a, t),
        else => data,
    };
}

fn slice(bytes: []const u8, at: usize, len: usize) Error![]const u8 {
    if (at > bytes.len or len > bytes.len - at) return error.InvalidFont;
    return bytes[at..][0..len];
}

fn unpackFirst(a: Allocator, t: Table) Error![]const u8 {
    const count = t.u16At(12);
    const parts = try a.alloc(Part, count);
    var total: usize = 0;
    for (parts, 0..) |*p, i| {
        const entry = try slice(t.bytes, 44 + i * 20, 20);
        const e: Table = .{ .bytes = entry };
        const packed_bytes = try slice(t.bytes, e.u32At(4), e.u32At(8));
        const len: usize = e.u32At(12);
        total += len;
        if (total > max_size or packed_bytes.len > len) return error.InvalidFont;
        p.* = .{ .tag = entry[0..4].*, .bytes = if (packed_bytes.len == len) packed_bytes else try inflate(a, packed_bytes, len) };
    }
    return assemble(a, t.u32At(4), parts);
}

fn inflate(a: Allocator, bytes: []const u8, len: usize) Error![]const u8 {
    const out = try a.alloc(u8, len);
    var in: std.Io.Reader = .fixed(bytes);
    var writer: std.Io.Writer = .fixed(out);
    var stream: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    const n = stream.reader.streamRemaining(&writer) catch return error.InvalidFont;
    if (n != len) return error.InvalidFont;
    return out;
}

const Stream = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(s: *Stream, n: usize) Error![]const u8 {
        const out = try slice(s.bytes, s.pos, n);
        s.pos += n;
        return out;
    }

    fn byte(s: *Stream) Error!u8 {
        return (try s.take(1))[0];
    }

    fn short(s: *Stream) Error!u16 {
        return std.mem.readInt(u16, (try s.take(2))[0..2], .big);
    }

    fn long(s: *Stream) Error!u32 {
        return std.mem.readInt(u32, (try s.take(4))[0..4], .big);
    }

    fn base128(s: *Stream) Error!u32 {
        var v: u32 = 0;
        for (0..5) |i| {
            const c = try s.byte();
            if ((i == 0 and c == 0x80) or v & 0xFE000000 != 0) return error.InvalidFont;
            v = v << 7 | (c & 0x7F);
            if (c & 0x80 == 0) return v;
        }
        return error.InvalidFont;
    }

    fn packedShort(s: *Stream) Error!u32 {
        const c = try s.byte();
        return switch (c) {
            253 => try s.short(),
            254 => @as(u32, try s.byte()) + 506,
            255 => @as(u32, try s.byte()) + 253,
            else => c,
        };
    }
};

const Entry = struct { tag: [4]u8, len: u32, stored: u32, is_changed: bool };

fn unpackSecond(a: Allocator, t: Table) Error![]const u8 {
    const flavor = t.u32At(4);
    if (flavor == 0x74746366) return error.InvalidFont;
    var directory: Stream = .{ .bytes = t.bytes, .pos = 48 };
    const entries = try a.alloc(Entry, t.u16At(12));
    var total: usize = 0;
    for (entries) |*e| {
        const flags = try directory.byte();
        const index: usize = flags & 63;
        e.tag = if (index == 63) (try directory.take(4))[0..4].* else known[index * 4 ..][0..4].*;
        e.len = try directory.base128();
        const is_outline = std.mem.eql(u8, &e.tag, "glyf") or std.mem.eql(u8, &e.tag, "loca");
        e.is_changed = flags >> 6 != @as(u8, if (is_outline) 3 else 0);
        e.stored = if (e.is_changed) try directory.base128() else e.len;
        total += e.stored;
        if (total > max_size) return error.InvalidFont;
    }
    const packed_bytes = try slice(t.bytes, directory.pos, t.u32At(20));
    const plain = brotli.decode(a, packed_bytes, total) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBrotli => return error.InvalidFont,
    };
    var parts: std.ArrayList(Part) = .empty;
    var body: Stream = .{ .bytes = plain };
    var outlines: ?Outlines = null;
    var metrics: ?[]const u8 = null;
    var metric_count: usize = 0;
    var head: ?*Part = null;
    try parts.ensureTotalCapacity(a, entries.len + 2);
    for (entries) |e| {
        const bytes = try body.take(e.stored);
        const eql = std.mem.eql;
        if (eql(u8, &e.tag, "hhea")) metric_count = (Table{ .bytes = bytes }).u16At(34);
        if (e.is_changed) {
            if (eql(u8, &e.tag, "glyf")) {
                outlines = try .init(a, bytes);
                parts.appendAssumeCapacity(.{ .tag = "glyf".*, .bytes = outlines.?.glyf });
                parts.appendAssumeCapacity(.{ .tag = "loca".*, .bytes = outlines.?.loca });
            } else if (eql(u8, &e.tag, "hmtx")) metrics = bytes else if (!eql(u8, &e.tag, "loca")) return error.InvalidFont;
            continue;
        }
        parts.appendAssumeCapacity(.{ .tag = e.tag, .bytes = bytes });
        if (eql(u8, &e.tag, "head")) head = &parts.items[parts.items.len - 1];
    }
    if (outlines) |o| {
        const h = head orelse return error.InvalidFont;
        if (h.bytes.len < 54) return error.InvalidFont;
        const copy = try a.dupe(u8, h.bytes);
        copy[50] = 0;
        copy[51] = 1;
        h.bytes = copy;
        if (metrics) |m| try parts.append(a, .{ .tag = "hmtx".*, .bytes = try restoreMetrics(a, m, metric_count, o.lefts) });
    } else if (metrics != null) return error.InvalidFont;
    return assemble(a, flavor, parts.items);
}

fn restoreMetrics(a: Allocator, bytes: []const u8, count: usize, lefts: []const i16) Error![]const u8 {
    var s: Stream = .{ .bytes = bytes };
    const flags = try s.byte();
    if (count == 0 or count > lefts.len) return error.InvalidFont;
    const widths = try s.take(count * 2);
    var out: std.ArrayList(u8) = try .initCapacity(a, count * 4 + (lefts.len - count) * 2);
    for (lefts, 0..) |left, i| {
        const is_stored = flags & (if (i < count) @as(u8, 1) else 2) == 0;
        if (i < count) out.appendSliceAssumeCapacity(widths[i * 2 ..][0..2]);
        put(&out, i16, if (is_stored) @bitCast(try s.short()) else left);
    }
    return out.items;
}

fn put(out: *std.ArrayList(u8), comptime T: type, v: T) void {
    std.mem.writeInt(T, out.addManyAsArrayAssumeCapacity(@sizeOf(T)), v, .big);
}

const Point = struct { x: i16, y: i16, on: bool };

const Outlines = struct {
    glyf: []const u8,
    loca: []const u8,
    lefts: []const i16,

    fn init(a: Allocator, bytes: []const u8) Error!Outlines {
        var header: Stream = .{ .bytes = bytes };
        _ = try header.long();
        const count: usize = try header.short();
        _ = try header.short();
        var streams: [7]Stream = undefined;
        var at: usize = 36;
        for (&streams) |*s| {
            const len = try header.long();
            s.* = .{ .bytes = try slice(bytes, at, len) };
            at += len;
        }
        const contours, const counts, const flags, const glyphs, const composites, const boxes, const instructions = .{ &streams[0], &streams[1], &streams[2], &streams[3], &streams[4], &streams[5], &streams[6] };
        const has_box = try boxes.take(((count + 31) >> 5) * 4);
        const lefts = try a.alloc(i16, count);
        var loca: std.ArrayList(u8) = try .initCapacity(a, (count + 1) * 4);
        var out: std.ArrayList(u8) = .empty;
        var points: std.ArrayList(Point) = .empty;
        for (lefts, 0..) |*left, i| {
            put(&loca, u32, @intCast(out.items.len));
            if (out.items.len > max_size) return error.InvalidFont;
            left.* = 0;
            const n: i16 = @bitCast(try contours.short());
            const is_boxed = has_box[i >> 3] & (@as(u8, 0x80) >> @intCast(i & 7)) != 0;
            if (n == 0) {
                if (is_boxed) return error.InvalidFont;
                continue;
            }
            try out.ensureUnusedCapacity(a, 10);
            put(&out, i16, n);
            if (n < 0) {
                if (!is_boxed) return error.InvalidFont;
                const box = try boxes.take(8);
                left.* = std.mem.readInt(i16, box[0..2], .big);
                out.appendSliceAssumeCapacity(box);
                try addComposite(a, &out, composites, glyphs, instructions);
            } else {
                points.clearRetainingCapacity();
                const ends = try a.alloc(u16, @intCast(n));
                defer a.free(ends);
                var total: u32 = 0;
                for (ends) |*end| {
                    total += try counts.packedShort();
                    if (total == 0 or total > 0xFFFF) return error.InvalidFont;
                    end.* = @intCast(total - 1);
                }
                var x: i32 = 0;
                var y: i32 = 0;
                var least = [2]i32{ std.math.maxInt(i16), std.math.maxInt(i16) };
                var most = [2]i32{ std.math.minInt(i16), std.math.minInt(i16) };
                try points.ensureUnusedCapacity(a, total);
                for (0..total) |_| {
                    const flag = try flags.byte();
                    const move = try step(flag & 0x7F, glyphs);
                    x += move[0];
                    y += move[1];
                    if (@abs(x) > 32767 or @abs(y) > 32767 or @abs(move[0]) > 32767 or @abs(move[1]) > 32767) return error.InvalidFont;
                    points.appendAssumeCapacity(.{ .x = @intCast(move[0]), .y = @intCast(move[1]), .on = flag & 0x80 == 0 });
                    least = .{ @min(least[0], x), @min(least[1], y) };
                    most = .{ @max(most[0], x), @max(most[1], y) };
                }
                _ = try instructions.take(try glyphs.packedShort());
                if (is_boxed) {
                    const box = try boxes.take(8);
                    left.* = std.mem.readInt(i16, box[0..2], .big);
                    out.appendSliceAssumeCapacity(box);
                } else {
                    left.* = @intCast(least[0]);
                    for ([_]i32{ least[0], least[1], most[0], most[1] }) |v| put(&out, i16, @intCast(v));
                }
                try out.ensureUnusedCapacity(a, ends.len * 2 + 2 + points.items.len * 5);
                for (ends) |end| put(&out, u16, end);
                put(&out, u16, 0);
                for (points.items) |p| out.appendAssumeCapacity(@intFromBool(p.on));
                for (points.items) |p| put(&out, i16, p.x);
                for (points.items) |p| put(&out, i16, p.y);
            }
            while (out.items.len % 4 != 0) try out.append(a, 0);
        }
        put(&loca, u32, @intCast(out.items.len));
        return .{ .glyf = out.items, .loca = loca.items, .lefts = lefts };
    }

    fn addComposite(a: Allocator, out: *std.ArrayList(u8), composites: *Stream, glyphs: *Stream, instructions: *Stream) Error!void {
        var has_instructions = false;
        while (true) {
            const flags = try composites.short();
            var size: usize = 2 + @as(usize, if (flags & 1 != 0) 4 else 2);
            if (flags & 0x8 != 0) size += 2 else if (flags & 0x40 != 0) size += 4 else if (flags & 0x80 != 0) size += 8;
            const rest = try composites.take(size);
            has_instructions = has_instructions or flags & 0x100 != 0;
            try out.ensureUnusedCapacity(a, 2 + size);
            put(out, u16, flags & ~@as(u16, 0x100));
            out.appendSliceAssumeCapacity(rest);
            if (flags & 0x20 == 0) break;
        }
        if (has_instructions) _ = try instructions.take(try glyphs.packedShort());
    }
};

fn step(flag: u8, s: *Stream) Error![2]i32 {
    const f: i32 = flag;
    const sign = struct {
        fn of(bit: i32, v: i32) i32 {
            return if (bit & 1 != 0) v else -v;
        }
    }.of;
    if (flag < 84) {
        const b: i32 = try s.byte();
        if (flag < 10) return .{ 0, sign(f, ((f & 14) << 7) + b) };
        if (flag < 20) return .{ sign(f, (((f - 10) & 14) << 7) + b), 0 };
        const g = f - 20;
        return .{ sign(f, 1 + (g & 0x30) + (b >> 4)), sign(f >> 1, 1 + ((g & 0x0C) << 2) + (b & 15)) };
    }
    if (flag < 120) {
        const g = f - 84;
        const x: i32 = try s.byte();
        const y: i32 = try s.byte();
        return .{ sign(f, 1 + (@divTrunc(g, 12) << 8) + x), sign(f >> 1, 1 + ((@rem(g, 12) >> 2) << 8) + y) };
    }
    if (flag < 124) {
        const a: i32 = try s.byte();
        const b: i32 = try s.byte();
        const c: i32 = try s.byte();
        return .{ sign(f, (a << 4) + (b >> 4)), sign(f >> 1, ((b & 15) << 8) + c) };
    }
    const x: i32 = try s.short();
    const y: i32 = try s.short();
    return .{ sign(f, x), sign(f >> 1, y) };
}

fn assemble(a: Allocator, flavor: u32, parts: []const Part) Error![]const u8 {
    var total: usize = 12 + parts.len * 16;
    for (parts) |p| total += std.mem.alignForward(usize, p.bytes.len, 4);
    if (total > max_size or parts.len > 4095) return error.InvalidFont;
    var out: std.ArrayList(u8) = try .initCapacity(a, total);
    put(&out, u32, flavor);
    put(&out, u16, @intCast(parts.len));
    for (0..3) |_| put(&out, u16, 0);
    var at: usize = 12 + parts.len * 16;
    for (parts) |p| {
        out.appendSliceAssumeCapacity(&p.tag);
        put(&out, u32, 0);
        put(&out, u32, @intCast(at));
        put(&out, u32, @intCast(p.bytes.len));
        at += std.mem.alignForward(usize, p.bytes.len, 4);
    }
    for (parts) |p| {
        out.appendSliceAssumeCapacity(p.bytes);
        while (out.items.len % 4 != 0) out.appendAssumeCapacity(0);
    }
    return out.items;
}
