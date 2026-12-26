const std = @import("std");
const Bits = @import("Bits.zig");
const Cabac = @import("Cabac.zig");
const Decoder = @import("Decoder.zig");
const predict = @import("predict.zig");
const tables = @import("tables.zig");
const transform = @import("transform.zig");
const Block = Decoder.Block;
const Motion = Decoder.Motion;
const Mv = Decoder.Mv;
const Picture = Decoder.Picture;

const Slice = @This();

const Error = error{InvalidH264};

d: *Decoder,
h: *const Decoder.Header,
p: *const Decoder.Parameters,
s: *const Decoder.Sequence,
picture: *Picture,
bits: *Bits,
cabac: Cabac = undefined,
lists: [2][32]*Picture = undefined,

index: usize = 0,
x: usize = 0,
y: usize = 0,
block: *Block = undefined,
motion: *Motion = undefined,
left: ?usize = null,
above: ?usize = null,
right: ?usize = null,
corner: ?usize = null,
qp: i32 = 0,
had_delta: bool = false,
large_mode: u8 = 0,
dc: [3][16]i32 = @splat(@splat(0)),
coefficients: [384]i32 align(64) = @splat(0),
planes: [3]Decoder.View = undefined,

fn column(i: usize) usize {
    return (i & 1) | (i >> 1 & 2);
}

fn row(i: usize) usize {
    return (i >> 1 & 1) | (i >> 2 & 2);
}

fn order(x: usize, y: usize) usize {
    return (x & 1) | (y & 1) << 1 | (x & 2) << 1 | (y & 2) << 2;
}

pub fn run(s: *Slice) void {
    s.qp = s.h.qp;
    for (&s.planes, 0..) |*plane, i| plane.* = Decoder.planeOf(s.picture.frame, i);
    if (s.p.cabac) {
        s.cabac = .init(s.bits.data, (s.bits.at + 7) / 8, s.h.table, @intCast(s.qp));
        s.runArithmetic() catch {
            s.block.slice = 0;
        };
    } else s.runVariable() catch {
        s.block.slice = 0;
    };
}

fn runArithmetic(s: *Slice) Error!void {
    for (s.h.first..s.d.blocks.len) |i| {
        s.begin(i);
        const is_skipped = s.h.kind != .i and s.readSkip();
        if (is_skipped) s.skip() else try s.macroblock();
        if (s.cabac.isOverrun()) return error.InvalidH264;
        if (s.cabac.terminate()) return;
    }
}

fn runVariable(s: *Slice) Error!void {
    var i: usize = s.h.first;
    while (i < s.d.blocks.len) : (i += 1) {
        if (s.h.kind != .i) {
            const count = s.bits.ue();
            if (count > s.d.blocks.len - i) return error.InvalidH264;
            for (0..count) |_| {
                s.begin(i);
                s.skip();
                i += 1;
            }
            if (i == s.d.blocks.len or (count > 0 and !s.bits.hasMore())) return;
        }
        s.begin(i);
        try s.macroblock();
        if (s.bits.overrun) return error.InvalidH264;
        if (!s.bits.hasMore()) return;
    }
}

fn begin(s: *Slice, i: usize) void {
    const columns = s.s.columns;
    s.index = i;
    s.x = i % columns;
    s.y = i / columns;
    s.block = &s.d.blocks[i];
    s.motion = &s.picture.motion()[i];
    s.block.* = .{
        .slice = s.d.last_slice,
        .qp = @intCast(s.qp),
        .qp_offsets = s.p.qp_offsets,
        .offsets = s.h.offsets,
        .filter = switch (s.h.filter) {
            0 => .on,
            1 => .off,
            else => .inside,
        },
    };
    s.motion.* = .{};
    s.left = if (s.x > 0) s.inSlice(i - 1) else null;
    s.above = if (s.y > 0) s.inSlice(i - columns) else null;
    s.right = if (s.y > 0 and s.x + 1 < columns) s.inSlice(i - columns + 1) else null;
    s.corner = if (s.y > 0 and s.x > 0) s.inSlice(i - columns - 1) else null;
}

fn inSlice(s: *const Slice, i: usize) ?usize {
    return if (s.d.blocks[i].slice == s.d.last_slice) i else null;
}

fn leftBlock(s: *const Slice) ?*const Block {
    return if (s.left) |i| &s.d.blocks[i] else null;
}

fn aboveBlock(s: *const Slice) ?*const Block {
    return if (s.above) |i| &s.d.blocks[i] else null;
}

fn contextOf(s: *const Slice, comptime check: fn (*const Block) bool) usize {
    return @as(usize, @intFromBool(if (s.leftBlock()) |b| check(b) else false)) + @intFromBool(if (s.aboveBlock()) |b| check(b) else false);
}

fn readSkip(s: *Slice) bool {
    const context = s.contextOf(struct {
        fn check(b: *const Block) bool {
            return !b.skip;
        }
    }.check);
    const is_skipped = s.cabac.bin(@as(usize, if (s.h.kind == .p) 11 else 24) + context);
    if (is_skipped) s.had_delta = false;
    return is_skipped;
}

fn skip(s: *Slice) void {
    s.block.skip = true;
    if (s.h.kind == .p) {
        const a = s.near(0, -1, 0);
        const b = s.near(0, 0, -1);
        const is_still = a == null or b == null or (a.?.ref == 0 and a.?.mv.eql(.{})) or (b.?.ref == 0 and b.?.mv.eql(.{}));
        s.fill(0, 0, 0, 4, 4, 0, if (is_still) .{} else s.expect(0, 0, 0, 0, 4));
    } else {
        s.block.direct = 15;
        s.direct(15);
    }
    s.predictInter();
}

fn macroblock(s: *Slice) Error!void {
    var kind: u32 = undefined;
    if (s.p.cabac) {
        kind = switch (s.h.kind) {
            .i => s.intraKind(3, true),
            .p => s.forwardKind(),
            .b => s.bothKind(),
        };
    } else kind = s.bits.ue();
    switch (s.h.kind) {
        .i => {},
        .p => {
            if (kind < 5) return s.interMacroblock(kind);
            kind -= 5;
        },
        .b => {
            if (kind < 23) return s.interMacroblock(kind);
            kind -= 23;
        },
    }
    if (kind > 25) return error.InvalidH264;
    return s.intraMacroblock(kind);
}

fn intraKind(s: *Slice, base: usize, in_intra: bool) u32 {
    const c = &s.cabac;
    var at = base;
    if (in_intra) {
        const context = s.contextOf(struct {
            fn check(b: *const Block) bool {
                return b.kind != .small;
            }
        }.check);
        if (!c.bin(at + context)) return 0;
        at += 2;
    } else if (!c.bin(at)) return 0;
    if (c.terminate()) return 25;
    const extra: usize = @intFromBool(in_intra);
    var kind: u32 = 1;
    if (c.bin(at + 1)) kind += 12;
    if (c.bin(at + 2)) kind += if (c.bin(at + 2 + extra)) 8 else 4;
    if (c.bin(at + 3 + extra)) kind += 2;
    if (c.bin(at + 3 + 2 * extra)) kind += 1;
    return kind;
}

fn forwardKind(s: *Slice) u32 {
    const c = &s.cabac;
    if (c.bin(14)) return 5 + s.intraKind(17, false);
    if (!c.bin(15)) return if (c.bin(16)) 3 else 0;
    return if (c.bin(17)) 1 else 2;
}

fn bothKind(s: *Slice) u32 {
    const c = &s.cabac;
    const context = s.contextOf(struct {
        fn check(b: *const Block) bool {
            return !(b.skip or b.is_direct);
        }
    }.check);
    if (!c.bin(27 + context)) return 0;
    if (!c.bin(30)) return 1 + @as(u32, @intFromBool(c.bin(32)));
    var v: u32 = @intFromBool(c.bin(31));
    for (0..3) |_| v = v << 1 | @intFromBool(c.bin(32));
    return switch (v) {
        0...7 => v + 3,
        13 => 23 + s.intraKind(32, false),
        14 => 11,
        15 => 22,
        else => (v << 1 | @intFromBool(c.bin(32))) - 4,
    };
}

fn intraMacroblock(s: *Slice, kind: u32) Error!void {
    const b = s.block;
    if (kind == 25) return s.rawMacroblock();
    if (kind == 0) {
        b.kind = .small;
        if (s.p.wide) b.wide = s.readWide();
        const step: usize = if (b.wide) 4 else 1;
        var i: usize = 0;
        while (i < 16) : (i += step) {
            const expected = s.expectMode(column(i), row(i));
            const mode = if (s.p.cabac) s.cabacMode(expected) else if (s.bits.bit()) expected else blk: {
                const v: i8 = @intCast(s.bits.take(3));
                break :blk if (v >= expected) v + 1 else v;
            };
            for (i..i + step) |j| b.modes[row(j) * 4 + column(j)] = mode;
        }
    } else {
        b.kind = .large;
        s.large_mode = @intCast((kind - 1) % 4);
        b.pattern = @intCast((kind - 1) / 4 % 3 << 4 | @as(u32, if (kind > 12) 15 else 0));
    }
    b.chroma_mode = if (s.p.cabac) s.cabacChromaMode() else blk: {
        const v = s.bits.ue();
        if (v > 3) return error.InvalidH264;
        break :blk @intCast(v);
    };
    if (kind == 0) try s.readPattern();
    try s.residual();
    try s.predictIntra();
}

fn expectMode(s: *const Slice, x: usize, y: usize) i8 {
    const a = if (x > 0) s.block.modes[y * 4 + x - 1] else s.modeOf(s.left, y * 4 + 3) orelse return 2;
    const b = if (y > 0) s.block.modes[y * 4 + x - 4] else s.modeOf(s.above, 12 + x) orelse return 2;
    return @min(a, b);
}

fn modeOf(s: *const Slice, i: ?usize, at: usize) ?i8 {
    const b = &s.d.blocks[i orelse return null];
    return if (s.p.constrained_intra and !b.isIntra()) null else b.modes[at];
}

fn cabacMode(s: *Slice, expected: i8) i8 {
    const c = &s.cabac;
    if (c.bin(68)) return expected;
    var v: i8 = 0;
    for (0..3) |i| v |= @as(i8, @intFromBool(c.bin(69))) << @intCast(i);
    return if (v >= expected) v + 1 else v;
}

fn cabacChromaMode(s: *Slice) u8 {
    const c = &s.cabac;
    const context = s.contextOf(struct {
        fn check(b: *const Block) bool {
            return b.chroma_mode != 0;
        }
    }.check);
    if (!c.bin(64 + context)) return 0;
    if (!c.bin(67)) return 1;
    return if (c.bin(67)) 3 else 2;
}

fn readWide(s: *Slice) bool {
    if (!s.p.cabac) return s.bits.bit();
    return s.cabac.bin(399 + s.contextOf(struct {
        fn check(b: *const Block) bool {
            return b.wide;
        }
    }.check));
}

fn readPattern(s: *Slice) Error!void {
    const b = s.block;
    if (!s.p.cabac) {
        const v = s.bits.ue();
        if (v > 47) return error.InvalidH264;
        b.pattern = if (b.isIntra()) tables.intra_cbp[v] else tables.inter_cbp[v];
        return;
    }
    const c = &s.cabac;
    const left: u8 = if (s.leftBlock()) |x| x.pattern else 15;
    const above: u8 = if (s.aboveBlock()) |x| x.pattern else 15;
    var v: u8 = 0;
    v |= @intFromBool(c.bin(73 + @as(usize, ~left >> 1 & 1) + (~above >> 1 & 2)));
    v |= @as(u8, @intFromBool(c.bin(73 + @as(usize, ~v & 1) + (~above >> 2 & 2)))) << 1;
    v |= @as(u8, @intFromBool(c.bin(73 + @as(usize, ~left >> 3 & 1) + ((~v & 1) << 1)))) << 2;
    v |= @as(u8, @intFromBool(c.bin(73 + @as(usize, ~v >> 2 & 1) + (~v & 2)))) << 3;
    const left_chroma = if (s.left != null) left >> 4 else 0;
    const above_chroma = if (s.above != null) above >> 4 else 0;
    if (c.bin(77 + @as(usize, @intFromBool(left_chroma != 0)) + 2 * @as(usize, @intFromBool(above_chroma != 0)))) {
        v |= if (c.bin(81 + @as(usize, @intFromBool(left_chroma == 2)) + 2 * @as(usize, @intFromBool(above_chroma == 2)))) 32 else 16;
    }
    b.pattern = v;
}

fn rawMacroblock(s: *Slice) Error!void {
    const b = s.block;
    b.kind = .raw;
    b.pattern = 0x2F;
    b.qp = 0;
    b.average = 7;
    b.total = @splat(16);
    b.coded = 0xFFFF;
    var source: []const u8 = undefined;
    if (s.p.cabac) {
        source = s.cabac.raw(384) orelse return error.InvalidH264;
    } else {
        s.bits.skip((8 - s.bits.at % 8) % 8);
        const at = s.bits.at / 8;
        s.bits.skip(384 * 8);
        if (s.bits.overrun) return error.InvalidH264;
        source = s.bits.data[at..][0..384];
    }
    s.had_delta = false;
    for (0..3) |plane| {
        const n: usize = if (plane == 0) 16 else 8;
        for (0..n) |y| {
            @memcpy(s.pixels(plane, 0, y)[0..n], source[0..n]);
            source = source[n..];
        }
    }
}

fn pixels(s: *const Slice, plane: usize, x: usize, y: usize) [*]u8 {
    const n: usize = if (plane == 0) 16 else 8;
    const p = s.planes[plane];
    return p.data + (s.y * n + y) * p.stride + s.x * n + x;
}

fn readDelta(s: *Slice) Error!void {
    var delta: i32 = 0;
    if (s.p.cabac) {
        const c = &s.cabac;
        var context: usize = @intFromBool(s.had_delta);
        var v: i32 = 0;
        while (c.bin(60 + context)) {
            context = 2 + (context >> 1);
            v += 1;
            if (v > 104) return error.InvalidH264;
        }
        s.had_delta = v != 0;
        delta = if (v & 1 != 0) (v + 1) >> 1 else -(v >> 1);
    } else {
        delta = s.bits.se();
        if (delta < -26 or delta > 25) return error.InvalidH264;
    }
    s.qp = @mod(s.qp + delta, 52);
    s.block.qp = @intCast(s.qp);
}

const Sink = struct {
    out: [*]i32,
    scan: [*]const u8,
    step: usize = 1,
    scale: ?[*]const i32 = null,
    round: i32 = 0,
    shift: u5 = 0,
};

fn read(s: *Slice, category: u3, context: usize, limit: u8, sink: Sink) u8 {
    var levels: [64]i32 = @splat(0);
    const count = if (s.p.cabac) blk: {
        if (category != 5 and !s.cabac.bin(85 + 4 * @as(usize, category) + context)) return 0;
        break :blk s.cabac.coefficients(category, limit, &levels);
    } else s.bits.coefficients(@intCast(context), limit, &levels);
    if (count == 0) return 0;
    var left = count;
    for (levels[0..limit], 0..) |level, i| {
        if (level == 0) continue;
        const to = sink.scan[i * sink.step];
        sink.out[to] = if (sink.scale) |scale| (level *% scale[to] +% sink.round) >> sink.shift else level;
        left -= 1;
        if (left == 0) break;
    }
    return count;
}

fn totalContext(s: *const Slice, base: usize, width: usize, x: usize, y: usize) usize {
    const here = &s.block.total;
    const a: ?u8 = if (x > 0) here[base + y * width + x - 1] else if (s.leftBlock()) |b| b.total[base + y * width + width - 1] else null;
    const b: ?u8 = if (y > 0) here[base + (y - 1) * width + x] else if (s.aboveBlock()) |b| b.total[base + (width - 1) * width + x] else null;
    if (s.p.cabac) {
        const other = @intFromBool(s.block.isIntra());
        return @as(usize, if (a) |v| @intFromBool(v != 0) else other) + 2 * @as(usize, if (b) |v| @intFromBool(v != 0) else other);
    }
    if (a != null and b != null) return (@as(usize, a.?) + b.? + 1) >> 1;
    return a orelse b orelse 0;
}

fn averageContext(s: *const Slice, plane: usize) usize {
    const other = @intFromBool(s.block.isIntra());
    const a: usize = if (s.leftBlock()) |b| b.average >> @intCast(plane) & 1 else other;
    const b: usize = if (s.aboveBlock()) |b| b.average >> @intCast(plane) & 1 else other;
    return a + 2 * b;
}

fn residual(s: *Slice) Error!void {
    const b = s.block;
    if (b.pattern == 0 and b.kind != .large) {
        s.had_delta = false;
        return;
    }
    try s.readDelta();
    const scales = &s.d.scales;
    const group: usize = if (b.isIntra()) 0 else 3;
    const qp = b.qp;
    if (b.kind == .large) {
        s.dc[0] = @splat(0);
        const context = if (s.p.cabac) s.averageContext(0) else s.totalContext(0, 4, 0, 0);
        if (s.read(0, context, 16, .{ .out = &s.dc[0], .scan = &tables.zigzag_4x4 }) > 0) {
            b.average |= 1;
            transform.hadamard4x4(&s.dc[0]);
            for (&s.dc[0]) |*v| v.* = (v.* *% scales.small[0][qp][0] +% 32) >> 6;
        }
    }
    for (0..4) |i| {
        if (b.pattern >> @intCast(i) & 1 == 0) continue;
        if (b.wide) {
            const x = column(i * 4);
            const y = row(i * 4);
            var sink: Sink = .{ .out = s.coefficients[i * 64 ..].ptr, .scan = &tables.zigzag_8x8, .scale = &scales.large[group / 3][qp], .round = 32, .shift = 6 };
            var any: u8 = 0;
            if (s.p.cabac) {
                any = s.read(5, 0, 64, sink);
                for (0..4) |j| b.total[(y + j / 2) * 4 + x + j % 2] = any;
            } else for (0..4) |j| {
                const bx = x + j % 2;
                const by = y + j / 2;
                sink.scan = @as([*]const u8, &tables.zigzag_8x8) + j;
                sink.step = 4;
                const count = s.read(5, s.totalContext(0, 4, bx, by), 16, sink);
                b.total[by * 4 + bx] = count;
                any |= count;
            }
            if (any != 0) b.coded |= @as(u16, 0x33) << @intCast(y * 4 + x);
        } else for (i * 4..i * 4 + 4) |j| {
            const x = column(j);
            const y = row(j);
            const is_large = b.kind == .large;
            const count = s.read(if (is_large) 1 else 2, s.totalContext(0, 4, x, y), if (is_large) 15 else 16, .{
                .out = s.coefficients[j * 16 ..].ptr,
                .scan = @as([*]const u8, &tables.zigzag_4x4) + @intFromBool(is_large),
                .scale = &scales.small[group][qp],
                .round = 8,
                .shift = 4,
            });
            b.total[y * 4 + x] = count;
            if (count > 0) b.coded |= @as(u16, 1) << @intCast(y * 4 + x);
        }
    }
    if (b.pattern >> 4 == 0) return;
    for (0..2) |c| {
        const scale = &scales.small[group + 1 + c][b.chromaQp(c)];
        var dc: [16]i32 = @splat(0);
        const context: usize = if (s.p.cabac) s.averageContext(c + 1) else Bits.chroma_dc;
        if (s.read(3, context, 4, .{ .out = &dc, .scan = &.{ 0, 1, 2, 3 } }) > 0) {
            b.average |= @as(u8, 2) << @intCast(c);
            const sum = dc[0] +% dc[1];
            const difference = dc[0] -% dc[1];
            const low = dc[2] +% dc[3];
            const low_difference = dc[2] -% dc[3];
            for ([4]i32{ sum +% low, difference +% low_difference, sum -% low, difference -% low_difference }, 0..) |v, i| {
                s.dc[c + 1][i] = (v *% scale[0]) >> 5;
            }
        }
    }
    if (b.pattern >> 4 == 1) return;
    for (0..2) |c| for (0..4) |i| {
        const base = 16 + c * 4;
        b.total[base + i] = s.read(4, s.totalContext(base, 2, i % 2, i / 2), 15, .{
            .out = s.coefficients[(16 + c * 4 + i) * 16 ..].ptr,
            .scan = @as([*]const u8, &tables.zigzag_4x4) + 1,
            .scale = &scales.small[group + 1 + c][b.chromaQp(c)],
            .round = 8,
            .shift = 4,
        });
    };
}

fn addSmall(s: *Slice, plane: usize, x: usize, y: usize, i: usize, count: u8, dc: ?i32) void {
    const c = s.coefficients[i * 16 ..][0..16];
    if (dc) |v| {
        if (v == 0 and count == 0) return;
        c[0] = v;
    } else if (count == 0) return;
    const stride = s.planes[plane].stride;
    const to = s.pixels(plane, x, y);
    if (dc != null and count == 0) {
        transform.addDc(4, to, stride, c[0]);
        c[0] = 0;
    } else transform.add4x4(to, stride, c);
}

fn addWide(s: *Slice, i: usize) void {
    const x = column(i * 4);
    const y = row(i * 4);
    if (s.block.coded >> @intCast(y * 4 + x) & 1 == 0) return;
    transform.add8x8(s.pixels(0, x * 4, y * 4), s.planes[0].stride, s.coefficients[i * 64 ..][0..64]);
}

fn addChroma(s: *Slice) void {
    if (s.block.pattern >> 4 == 0) return;
    for (1..3) |plane| {
        for (0..4) |i| s.addSmall(plane, i % 2 * 4, i / 2 * 4, 12 + plane * 4 + i, s.block.total[12 + plane * 4 + i], s.dc[plane][i]);
        s.dc[plane] = @splat(0);
    }
}

fn usable(s: *const Slice, i: ?usize) bool {
    return if (i) |x| !s.p.constrained_intra or s.d.blocks[x].isIntra() else false;
}

fn predictIntra(s: *Slice) Error!void {
    const b = s.block;
    const left = s.usable(s.left);
    const above = s.usable(s.above);
    const corner = s.usable(s.corner);
    const right = s.usable(s.right);
    const stride = s.planes[0].stride;
    if (b.kind == .large) {
        if (!predict.wide(16, s.pixels(0, 0, 0), stride, switch (s.large_mode) {
            0 => .vertical,
            1 => .horizontal,
            2 => .dc,
            else => .plane,
        }, .{ .left = left, .above = above, .corner = corner })) return error.InvalidH264;
        for (0..16) |i| {
            const x = column(i);
            const y = row(i);
            s.addSmall(0, x * 4, y * 4, i, b.total[y * 4 + x], s.dc[0][y * 4 + x]);
        }
    } else {
        const n: usize = if (b.wide) 2 else 1;
        var i: usize = 0;
        while (i < 16) : (i += n * n) {
            const x = column(i);
            const y = row(i);
            const edges: predict.Edges = .{
                .left = x > 0 or left,
                .above = y > 0 or above,
                .corner = if (x > 0 and y > 0) true else if (x > 0) above else if (y > 0) left else corner,
                .right = if (y == 0) (if (x + n < 4) above else right) else x + n < 4 and order(x + n, y - 1) < i,
            };
            const mode: u8 = @intCast(b.modes[y * 4 + x]);
            const to = s.pixels(0, x * 4, y * 4);
            if (!if (b.wide) predict.directional(8, to, stride, mode, edges) else predict.directional(4, to, stride, mode, edges)) return error.InvalidH264;
            if (b.wide) s.addWide(i / 4) else s.addSmall(0, x * 4, y * 4, i, b.total[y * 4 + x], null);
        }
    }
    for (1..3) |plane| if (!predict.wide(8, s.pixels(plane, 0, 0), s.planes[plane].stride, switch (b.chroma_mode) {
        0 => .dc,
        1 => .horizontal,
        2 => .vertical,
        else => .plane,
    }, .{ .left = left, .above = above, .corner = corner })) return error.InvalidH264;
    s.addChroma();
}

const Near = struct { ref: i32, mv: Mv };

fn near(s: *const Slice, list: usize, x: i32, y: i32) ?Near {
    const m = if (x >= 0 and y >= 0) s.motion else &s.picture.motion()[(if (y >= 0) s.left else if (x < 0) s.corner else if (x < 4) s.above else s.right) orelse return null];
    const i: usize = @intCast((y & 3) * 4 + (x & 3));
    return .{ .ref = m.ref[list][i / 8 * 2 + i % 4 / 2], .mv = m.mv[list][i] };
}

fn nearRight(s: *const Slice, list: usize, x: i32, y: i32, w: i32) ?Near {
    const is_hidden = y > 0 and (x + w >= 4 or order(@intCast(x + w), @intCast(y - 1)) > order(@intCast(x), @intCast(y)));
    return (if (is_hidden) null else s.near(list, x + w, y - 1)) orelse s.near(list, x - 1, y - 1);
}

fn expect(s: *const Slice, list: usize, ref: i32, x: i32, y: i32, w: i32) Mv {
    const a = s.near(list, x - 1, y);
    const b = s.near(list, x, y - 1);
    const c = s.nearRight(list, x, y, w);
    if (b == null and c == null) if (a) |v| return v.mv;
    const all = [3]Near{ a orelse .{ .ref = -1, .mv = .{} }, b orelse .{ .ref = -1, .mv = .{} }, c orelse .{ .ref = -1, .mv = .{} } };
    var count: usize = 0;
    var only: Mv = .{};
    for (all) |v| if (v.ref == ref) {
        count += 1;
        only = v.mv;
    };
    if (count == 1) return only;
    return .{ .x = median(all[0].mv.x, all[1].mv.x, all[2].mv.x), .y = median(all[0].mv.y, all[1].mv.y, all[2].mv.y) };
}

fn median(a: i16, b: i16, c: i16) i16 {
    return @max(@min(a, b), @min(@max(a, b), c));
}

fn fill(s: *Slice, list: usize, x: usize, y: usize, w: usize, h: usize, ref: i8, mv: Mv) void {
    for (y..y + h) |j| @memset(s.motion.mv[list][j * 4 + x ..][0..w], mv);
    s.setRef(list, x, y, w, h, ref);
}

fn setRef(s: *Slice, list: usize, x: usize, y: usize, w: usize, h: usize, ref: i8) void {
    const id = if (ref >= 0) s.lists[list][@intCast(ref)].id else 0;
    for (y / 2..(y + h + 1) / 2) |j| for (x / 2..(x + w + 1) / 2) |i| {
        s.motion.ref[list][j * 2 + i] = ref;
        s.motion.id[list][j * 2 + i] = id;
    };
}

fn readRef(s: *Slice, list: usize, x: usize, y: usize) Error!i8 {
    const count = s.h.counts[list];
    if (count == 1) return 0;
    var ref: u32 = 0;
    if (s.p.cabac) {
        var context = @as(usize, @intFromBool(s.isLater(list, x, y, 1))) + 2 * @as(usize, @intFromBool(s.isLater(list, x, y, 4)));
        while (s.cabac.bin(54 + context)) {
            ref += 1;
            context = (context >> 2) + 4;
            if (ref >= 32) return error.InvalidH264;
        }
    } else ref = s.bits.te(count);
    if (ref >= count) return error.InvalidH264;
    return @intCast(ref);
}

fn isLater(s: *const Slice, list: usize, x: usize, y: usize, comptime back: usize) bool {
    const i = y * 4 + x;
    const inside = if (back == 1) x > 0 else y > 0;
    const at_block = if (inside) s.index else (if (back == 1) s.left else s.above) orelse return false;
    const j = if (inside) i - back else if (back == 1) i + 3 else i + 12;
    const quarter = j / 8 * 2 + j % 4 / 2;
    return s.picture.motion()[at_block].ref[list][quarter] > 0 and s.d.blocks[at_block].direct >> @intCast(quarter) & 1 == 0;
}

fn readMotion(s: *Slice, list: usize, x: usize, y: usize, w: usize, h: usize, expected: Mv) Error!void {
    var change: [2]i32 = undefined;
    if (s.p.cabac) {
        const i = y * 4 + x;
        const none: [2]u8 = .{ 0, 0 };
        const a = if (x > 0) s.block.mvd[list][i - 1] else if (s.leftBlock()) |b| b.mvd[list][i + 3] else none;
        const b = if (y > 0) s.block.mvd[list][i - 4] else if (s.aboveBlock()) |b| b.mvd[list][i + 12] else none;
        var sizes: [2]u8 = undefined;
        for (&change, &sizes, a, b, [2]usize{ 40, 47 }) |*to, *size, p, q, base| {
            to.* = s.cabacChange(base, @as(u32, p) + q);
            size.* = @intCast(@min(255, @abs(to.*)));
        }
        for (y..y + h) |j| @memset(s.block.mvd[list][j * 4 + x ..][0..w], sizes);
    } else for (&change) |*to| {
        to.* = s.bits.se();
    }
    const mv: Mv = .{ .x = @truncate(expected.x +% change[0]), .y = @truncate(expected.y +% change[1]) };
    for (y..y + h) |j| @memset(s.motion.mv[list][j * 4 + x ..][0..w], mv);
}

fn cabacChange(s: *Slice, base: usize, sum: u32) i32 {
    const c = &s.cabac;
    if (!c.bin(base + @as(usize, @intFromBool(sum > 2)) + @intFromBool(sum > 32))) return 0;
    var v: i32 = 1;
    var context = base + 3;
    while (v < 9 and c.bin(context)) : (v += 1) if (v < 4) {
        context += 1;
    };
    if (v == 9) v += c.golomb(3);
    return if (c.bypass()) -v else v;
}

const both_parts = [23][3]u8{
    .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 2, 0 }, .{ 0, 3, 0 },
    .{ 1, 1, 1 }, .{ 2, 1, 1 }, .{ 1, 2, 2 }, .{ 2, 2, 2 },
    .{ 1, 1, 2 }, .{ 2, 1, 2 }, .{ 1, 2, 1 }, .{ 2, 2, 1 },
    .{ 1, 1, 3 }, .{ 2, 1, 3 }, .{ 1, 2, 3 }, .{ 2, 2, 3 },
    .{ 1, 3, 1 }, .{ 2, 3, 1 }, .{ 1, 3, 2 }, .{ 2, 3, 2 },
    .{ 1, 3, 3 }, .{ 2, 3, 3 }, .{ 3, 0, 0 },
};
const forward_parts = [5][3]u8{ .{ 0, 1, 0 }, .{ 1, 1, 1 }, .{ 2, 1, 1 }, .{ 3, 0, 0 }, .{ 3, 0, 0 } };
const both_quarters = [13][2]u8{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 1 }, .{ 2, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 1, 3 }, .{ 2, 3 }, .{ 3, 1 }, .{ 3, 2 }, .{ 3, 3 } };

fn interMacroblock(s: *Slice, kind: u32) Error!void {
    const b = s.block;
    const is_both = s.h.kind == .b;
    const lists: usize = if (is_both) 2 else 1;
    var may_be_wide = true;
    if (is_both and kind == 0) {
        b.direct = 15;
        b.is_direct = true;
        s.direct(15);
        may_be_wide = s.s.direct_large;
    } else {
        const shape, const first, const second = if (is_both) both_parts[kind] else forward_parts[kind];
        if (shape == 3) {
            may_be_wide = try s.readQuarters(!is_both and kind == 4);
        } else {
            const w: usize = if (shape == 2) 2 else 4;
            const h: usize = if (shape == 1) 2 else 4;
            const uses = [2]u8{ first, second };
            const count: usize = if (shape == 0) 1 else 2;
            for (0..lists) |list| for (0..count) |i| {
                const x = if (shape == 2) i * 2 else 0;
                const y = if (shape == 1) i * 2 else 0;
                if (uses[i] >> @intCast(list) & 1 != 0) s.setRef(list, x, y, w, h, try s.readRef(list, x, y));
            };
            for (0..lists) |list| for (0..count) |i| {
                if (uses[i] >> @intCast(list) & 1 == 0) continue;
                const x: i32 = if (shape == 2) @intCast(i * 2) else 0;
                const y: i32 = if (shape == 1) @intCast(i * 2) else 0;
                const ref: i32 = s.motion.ref[list][if (shape == 1) i * 2 else i];
                const favorite = switch (shape) {
                    0 => null,
                    1 => if (i == 0) s.near(list, 0, -1) else s.near(list, -1, 2),
                    else => if (i == 0) s.near(list, -1, 0) else s.nearRight(list, 2, 0, 2),
                };
                const expected = if (favorite != null and favorite.?.ref == ref) favorite.?.mv else s.expect(list, ref, x, y, @intCast(w));
                try s.readMotion(list, @intCast(x), @intCast(y), w, h, expected);
            };
        }
    }
    try s.readPattern();
    if (s.p.wide and b.pattern & 15 != 0 and may_be_wide) b.wide = s.readWide();
    try s.residual();
    s.predictInter();
    if (b.pattern & 15 != 0) {
        if (b.wide) {
            for (0..4) |i| s.addWide(i);
        } else for (0..16) |i| {
            const x = column(i);
            const y = row(i);
            s.addSmall(0, x * 4, y * 4, i, b.total[y * 4 + x], null);
        }
    }
    s.addChroma();
}

fn readQuarters(s: *Slice, no_refs: bool) Error!bool {
    const is_both = s.h.kind == .b;
    const lists: usize = if (is_both) 2 else 1;
    var kinds: [4][2]u8 = undefined;
    var may_be_wide = true;
    for (&kinds, 0..) |*kind, i| {
        if (is_both) {
            const v = if (s.p.cabac) s.bothQuarter() else s.bits.ue();
            if (v > 12) return error.InvalidH264;
            kind.* = both_quarters[v];
            if (v == 0) {
                s.block.direct |= @as(u8, 1) << @intCast(i);
                may_be_wide = may_be_wide and s.s.direct_large;
            }
        } else {
            const v = if (s.p.cabac) s.forwardQuarter() else s.bits.ue();
            if (v > 3) return error.InvalidH264;
            kind.* = .{ @intCast(v), 1 };
        }
        if (kind[0] != 0) may_be_wide = false;
    }
    if (s.block.direct != 0) s.direct(s.block.direct);
    for (0..lists) |list| for (kinds, 0..) |kind, i| {
        if (kind[1] >> @intCast(list) & 1 == 0) continue;
        const x = i % 2 * 2;
        const y = i / 2 * 2;
        s.setRef(list, x, y, 2, 2, if (no_refs) 0 else try s.readRef(list, x, y));
    };
    for (0..lists) |list| for (kinds, 0..) |kind, i| {
        if (kind[1] >> @intCast(list) & 1 == 0) continue;
        const w: usize = if (kind[0] & 2 != 0) 1 else 2;
        const h: usize = if (kind[0] & 1 != 0) 1 else 2;
        var y: usize = i / 2 * 2;
        while (y < i / 2 * 2 + 2) : (y += h) {
            var x: usize = i % 2 * 2;
            while (x < i % 2 * 2 + 2) : (x += w) {
                try s.readMotion(list, x, y, w, h, s.expect(list, s.motion.ref[list][i], @intCast(x), @intCast(y), @intCast(w)));
            }
        }
    };
    return may_be_wide;
}

fn forwardQuarter(s: *Slice) u32 {
    const c = &s.cabac;
    if (c.bin(21)) return 0;
    if (!c.bin(22)) return 1;
    return if (c.bin(23)) 2 else 3;
}

fn bothQuarter(s: *Slice) u32 {
    const c = &s.cabac;
    if (!c.bin(36)) return 0;
    if (!c.bin(37)) return 1 + @as(u32, @intFromBool(c.bin(39)));
    var v: u32 = 3;
    if (c.bin(38)) {
        if (c.bin(39)) return 11 + @as(u32, @intFromBool(c.bin(39)));
        v += 4;
    }
    if (c.bin(39)) v += 2;
    return v + @intFromBool(c.bin(39));
}

fn scaleOf(s: *const Slice, first: *const Picture, second: *const Picture) ?i32 {
    const span = std.math.clamp(second.poc -% first.poc, -128, 127);
    if (span == 0 or first.reference == .long) return null;
    const distance = std.math.clamp(s.picture.poc -% first.poc, -128, 127);
    const factor = @divTrunc(16384 + @as(i32, @intCast(@abs(@divTrunc(span, 2)))), span);
    return std.math.clamp((distance * factor + 32) >> 6, -1024, 1023);
}

fn direct(s: *Slice, quarters: u8) void {
    const other = s.lists[1][0];
    const there = &other.motion()[s.index];
    var refs: [2]i32 = undefined;
    var mvs: [2]Mv = @splat(.{});
    if (s.h.spatial) {
        for (&refs, &mvs, 0..) |*ref, *mv, list| {
            ref.* = -1;
            for ([3]?Near{ s.near(list, -1, 0), s.near(list, 0, -1), s.nearRight(list, 0, 0, 4) }) |n| if (n) |v| {
                if (v.ref >= 0 and (ref.* < 0 or v.ref < ref.*)) ref.* = v.ref;
            };
            if (ref.* >= 0) mv.* = s.expect(list, ref.*, 0, 0, 4);
        }
        if (refs[0] < 0 and refs[1] < 0) refs = .{ 0, 0 };
    }
    for (0..4) |quarter| {
        if (quarters >> @intCast(quarter) & 1 == 0) continue;
        const x = quarter % 2 * 2;
        const y = quarter / 2 * 2;
        const from: usize = if (there.ref[0][quarter] >= 0) 0 else 1;
        const their_ref = there.ref[from][quarter];
        if (!s.h.spatial) {
            refs = .{ 0, 0 };
            if (their_ref >= 0) for (s.lists[0][0..s.h.counts[0]], 0..) |p, i| if (p.id == there.id[from][quarter]) {
                refs[0] = @intCast(i);
                break;
            };
        }
        for (0..2) |list| s.setRef(list, x, y, 2, 2, @intCast(refs[list]));
        const scale = if (s.h.spatial) null else s.scaleOf(s.lists[0][@intCast(refs[0])], other);
        for (0..4) |i| {
            const at_x = x + i % 2;
            const at_y = y + i / 2;
            const source = if (s.s.direct_large) y / 2 * 12 + x / 2 * 3 else at_y * 4 + at_x;
            const theirs: Mv = if (their_ref >= 0) there.mv[from][source] else .{};
            const to = at_y * 4 + at_x;
            if (s.h.spatial) {
                const is_still = other.reference != .long and their_ref == 0 and @abs(theirs.x) <= 1 and @abs(theirs.y) <= 1;
                for (0..2) |list| s.motion.mv[list][to] = if (refs[list] < 0 or (refs[list] == 0 and is_still)) .{} else mvs[list];
            } else if (scale) |f| {
                const first: Mv = .{ .x = @truncate((f * theirs.x + 128) >> 8), .y = @truncate((f * theirs.y + 128) >> 8) };
                s.motion.mv[0][to] = first;
                s.motion.mv[1][to] = .{ .x = first.x -% theirs.x, .y = first.y -% theirs.y };
            } else {
                s.motion.mv[0][to] = theirs;
                s.motion.mv[1][to] = .{};
            }
        }
    }
}

fn isEven(mv: *const [16]Mv, start: usize, w: usize, h: usize) bool {
    for (0..h) |y| for (0..w) |x| if (!mv[start + y * 4 + x].eql(mv[start])) return false;
    return true;
}

fn predictInter(s: *Slice) void {
    const m = s.motion;
    var quarters_match = true;
    for (0..2) |list| {
        const ref = m.ref[list];
        if (@as(u32, @bitCast(ref)) != @as(u32, @as(u8, @bitCast(ref[0]))) * 0x01010101) quarters_match = false;
    }
    if (quarters_match and isEven(&m.mv[0], 0, 4, 4) and isEven(&m.mv[1], 0, 4, 4)) {
        s.block.uniform = true;
        return s.predictPart(0, 0, 4, 4);
    }
    for (0..2) |half| {
        if (m.ref[0][half * 2] == m.ref[0][half * 2 + 1] and m.ref[1][half * 2] == m.ref[1][half * 2 + 1] and isEven(&m.mv[0], half * 8, 4, 2) and isEven(&m.mv[1], half * 8, 4, 2)) {
            s.predictPart(0, half * 2, 4, 2);
            continue;
        }
        for (0..2) |side| {
            const start = half * 8 + side * 2;
            if (isEven(&m.mv[0], start, 2, 2) and isEven(&m.mv[1], start, 2, 2)) {
                s.predictPart(side * 2, half * 2, 2, 2);
            } else for (0..4) |i| s.predictPart(side * 2 + i % 2, half * 2 + i / 2, 1, 1);
        }
    }
}

fn predictPart(s: *Slice, x: usize, y: usize, w: usize, h: usize) void {
    const m = s.motion;
    const quarter = y / 2 * 2 + x / 2;
    const refs = [2]i8{ m.ref[0][quarter], m.ref[1][quarter] };
    const is_explicit = if (s.h.kind == .p) s.p.weighted else s.p.weighted_mode == 1;
    if (refs[0] >= 0 and refs[1] >= 0) {
        const pictures = [2]*Picture{ s.lists[0][@intCast(refs[0])], s.lists[1][@intCast(refs[1])] };
        var implicit: [2]predict.Weight = @splat(.{ .scale = 32 });
        if (s.p.weighted_mode == 2 and pictures[1].reference != .long) if (s.scaleOf(pictures[0], pictures[1])) |f| {
            const second = f >> 2;
            if (second >= -64 and second <= 128) implicit = .{ .{ .scale = 64 - second }, .{ .scale = second } };
        };
        for (0..3) |plane| {
            var buffers: [2][16 * 16]u8 = undefined;
            const n: usize = if (plane == 0) 4 else 2;
            for (&buffers, pictures, 0..) |*b, p, list| s.fetch(plane, p, m.mv[list][y * 4 + x], x, y, w * n, h * n, b, 16);
            const to = s.pixels(plane, x * n, y * n);
            const stride = s.planes[plane].stride;
            if (is_explicit) {
                const weights = [2]predict.Weight{ s.h.weights[0][@intCast(refs[0])][plane], s.h.weights[1][@intCast(refs[1])][plane] };
                predict.weighBoth(w * n, h * n, to, stride, &buffers[0], &buffers[1], s.h.shifts[@min(plane, 1)], weights);
            } else if (implicit[0].scale != 32) {
                predict.weighBoth(w * n, h * n, to, stride, &buffers[0], &buffers[1], 5, implicit);
            } else predict.average(w * n, h * n, to, stride, &buffers[0], &buffers[1]);
        }
        return;
    }
    const list: usize = if (refs[0] >= 0) 0 else 1;
    const ref: usize = @intCast(@max(0, refs[list]));
    for (0..3) |plane| {
        const n: usize = if (plane == 0) 4 else 2;
        const to = s.pixels(plane, x * n, y * n);
        const stride = s.planes[plane].stride;
        s.fetch(plane, s.lists[list][ref], m.mv[list][y * 4 + x], x, y, w * n, h * n, to, stride);
        if (is_explicit) {
            const weight = s.h.weights[list][ref][plane];
            const shift = s.h.shifts[@min(plane, 1)];
            if (weight.scale != @as(i32, 1) << shift or weight.offset != 0) predict.weigh(w * n, h * n, to, stride, shift, weight);
        }
    }
}

fn fetch(s: *const Slice, plane: usize, p: *const Picture, mv: Mv, x: usize, y: usize, w: usize, h: usize, to: [*]u8, to_stride: usize) void {
    const from = Decoder.planeOf(p.frame, plane);
    const is_luma = plane == 0;
    const n: i32 = if (is_luma) 16 else 8;
    const fraction: u4 = if (is_luma) 2 else 3;
    const left = @as(i32, @intCast(s.x)) * n + @as(i32, @intCast(x)) * @divExact(n, 4) + (mv.x >> @intCast(fraction));
    const top = @as(i32, @intCast(s.y)) * n + @as(i32, @intCast(y)) * @divExact(n, 4) + (mv.y >> @intCast(fraction));
    const width = @as(i32, @intCast(s.s.columns)) * n;
    const height = @as(i32, @intCast(s.s.rows)) * n;
    const before: i32 = if (is_luma) 2 else 0;
    const after: i32 = if (is_luma) 3 else 1;
    const right = left + @as(i32, @intCast(w)) + after;
    const bottom = top + @as(i32, @intCast(h)) + after;
    var source: [*]const u8 = undefined;
    var stride = from.stride;
    var patch: [24 * 24]u8 = undefined;
    if (left - before >= 0 and top - before >= 0 and right <= width and bottom <= height) {
        source = from.data + @as(usize, @intCast(top)) * stride + @as(usize, @intCast(left));
    } else {
        stride = 24;
        source = patch[@intCast(before * 24 + before)..].ptr;
        for (0..@intCast(bottom - top + before)) |j| {
            const line = from.data + @as(usize, @intCast(std.math.clamp(top - before + @as(i32, @intCast(j)), 0, height - 1))) * from.stride;
            for (0..@intCast(right - left + before)) |i| patch[j * 24 + i] = line[@intCast(std.math.clamp(left - before + @as(i32, @intCast(i)), 0, width - 1))];
        }
    }
    if (is_luma) {
        predict.luma(w, h, to, to_stride, source, stride, @intCast(mv.x & 3), @intCast(mv.y & 3));
    } else predict.chroma(w, h, to, to_stride, source, stride, @intCast(mv.x & 7), @intCast(mv.y & 7));
}
