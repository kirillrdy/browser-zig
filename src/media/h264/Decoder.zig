const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bits = @import("Bits.zig");
const Frame = @import("../Frame.zig");
const Slice = @import("Slice.zig");
const filter = @import("filter.zig");
const predict = @import("predict.zig");
const tables = @import("tables.zig");

const Decoder = @This();

pub const Error = error{ InvalidH264, UnsupportedH264, OutOfMemory };

pub const Output = struct { frame: *Frame, time: i64, end: i64 };

const max_blocks = 512;

pub const Mv = extern struct {
    x: i16 = 0,
    y: i16 = 0,

    pub fn eql(a: Mv, b: Mv) bool {
        return a.x == b.x and a.y == b.y;
    }

    fn isFar(a: Mv, b: Mv) bool {
        return @abs(@as(i32, a.x) - b.x) >= 4 or @abs(@as(i32, a.y) - b.y) >= 4;
    }
};

pub const Motion = extern struct {
    mv: [2][16]Mv = @splat(@splat(.{})),
    ref: [2][4]i8 = @splat(@splat(-1)),
    id: [2][4]u32 = @splat(@splat(0)),
};

pub fn quarterOf(i: usize) usize {
    return i / 8 * 2 + i % 4 / 2;
}

pub const Block = struct {
    slice: u32 = 0,
    kind: enum(u8) { small, large, raw, inter } = .inter,
    skip: bool = false,
    direct: u8 = 0,
    is_direct: bool = false,
    wide: bool = false,
    pattern: u8 = 0,
    average: u8 = 0,
    chroma_mode: u8 = 0,
    qp: u8 = 0,
    uniform: bool = false,
    coded: u16 = 0,
    filter: enum(u8) { on, off, inside } = .on,
    offsets: [2]i8 = .{ 0, 0 },
    qp_offsets: [2]i8 = .{ 0, 0 },
    total: [24]u8 = @splat(0),
    modes: [16]i8 = @splat(2),
    mvd: [2][16][2]u8 = @splat(@splat(.{ 0, 0 })),

    pub fn isIntra(b: *const Block) bool {
        return b.kind != .inter;
    }

    pub fn chromaQp(b: *const Block, plane: usize) u8 {
        return tables.chroma_qp[@intCast(std.math.clamp(@as(i32, b.qp) + b.qp_offsets[plane], 0, 51))];
    }
};

pub const Picture = struct {
    frame: *Frame,
    id: u32,
    poc: i32 = 0,
    number: u32 = 0,
    long: u32 = 0,
    reference: enum { none, short, long } = .none,
    waiting: bool = false,
    time: i64 = 0,
    end: i64 = 0,

    pub fn motion(p: *const Picture) []Motion {
        return @ptrCast(p.frame.motion);
    }
};

const Scaling = struct {
    small: [6][16]u8 = @splat(@splat(16)),
    large: [2][64]u8 = @splat(@splat(16)),
};

const default_scaling: Scaling = .{
    .small = .{ tables.intra_scaling_4x4, tables.intra_scaling_4x4, tables.intra_scaling_4x4, tables.inter_scaling_4x4, tables.inter_scaling_4x4, tables.inter_scaling_4x4 },
    .large = .{ tables.intra_scaling_8x8, tables.inter_scaling_8x8 },
};

pub const Sequence = struct {
    profile: u8 = 0,
    level: u8 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    crop: [4]u32 = @splat(0),
    number_bits: u6 = 4,
    poc_type: u32 = 0,
    poc_bits: u6 = 4,
    delta_always_zero: bool = false,
    offset_unreferenced: i32 = 0,
    offset_bottom: i32 = 0,
    cycle: [255]i32 = @splat(0),
    cycle_length: u8 = 0,
    max_refs: u32 = 0,
    frames_only: bool = true,
    direct_large: bool = false,
    has_scaling: bool = false,
    scaling: Scaling = .{},
    reorder: ?u32 = null,
    colors: Frame.Colors = .{},

    fn numberRange(s: *const Sequence) i32 {
        return @as(i32, 1) << @intCast(s.number_bits);
    }

    fn delay(s: *const Sequence) u32 {
        if (s.reorder) |n| return n;
        if (s.poc_type == 2 or s.profile == 66) return 0;
        const most: u32 = switch (s.level) {
            0...10 => 396,
            11 => 900,
            12, 13, 20 => 2376,
            21 => 4752,
            22, 30 => 8100,
            31 => 18000,
            32 => 20480,
            40, 41 => 32768,
            42 => 34816,
            50 => 110400,
            51, 52 => 184320,
            else => 696320,
        };
        return @max(s.max_refs, @min(16, most / (s.columns * s.rows)));
    }
};

pub const Parameters = struct {
    sequence: u5 = 0,
    cabac: bool = false,
    has_field_order: bool = false,
    counts: [2]u32 = .{ 1, 1 },
    weighted: bool = false,
    weighted_mode: u2 = 0,
    qp: i32 = 26,
    qp_offsets: [2]i8 = .{ 0, 0 },
    has_filter_control: bool = false,
    constrained_intra: bool = false,
    has_redundant: bool = false,
    wide: bool = false,
    has_scaling: bool = false,
    scaling: Scaling = .{},
};

pub const Scales = struct {
    small: [6][52][16]i32,
    large: [2][52][64]i32,

    fn init(lists: *const Scaling) Scales {
        const small = [6][3]i32{ .{ 10, 16, 13 }, .{ 11, 18, 14 }, .{ 13, 20, 16 }, .{ 14, 23, 18 }, .{ 16, 25, 20 }, .{ 18, 29, 23 } };
        const large = [6][6]i32{ .{ 20, 18, 32, 19, 25, 24 }, .{ 22, 19, 35, 21, 28, 26 }, .{ 26, 23, 42, 24, 33, 31 }, .{ 28, 25, 45, 26, 35, 33 }, .{ 32, 28, 51, 30, 40, 38 }, .{ 36, 32, 58, 34, 46, 43 } };
        var s: Scales = undefined;
        for (0..52) |qp| {
            const shift: u5 = @intCast(qp / 6);
            for (&s.small, &lists.small) |*out, list| for (&out[qp], list, 0..) |*o, weight, i| {
                const x = i % 4;
                const y = i / 4;
                const which: usize = if (x % 2 == 0 and y % 2 == 0) 0 else if (x % 2 == 1 and y % 2 == 1) 1 else 2;
                o.* = small[qp % 6][which] * weight << shift;
            };
            for (&s.large, &lists.large) |*out, list| for (&out[qp], list, 0..) |*o, weight, i| {
                const x = i % 8;
                const y = i / 8;
                const which: usize = if (x % 4 == 0 and y % 4 == 0)
                    0
                else if (x % 2 == 1 and y % 2 == 1)
                    1
                else if (x % 4 == 2 and y % 4 == 2)
                    2
                else if ((x % 4 == 0 and y % 2 == 1) or (x % 2 == 1 and y % 4 == 0))
                    3
                else if ((x % 4 == 0 and y % 4 == 2) or (x % 4 == 2 and y % 4 == 0))
                    4
                else
                    5;
                o.* = large[qp % 6][which] * weight << shift;
            };
        }
        return s;
    }
};

const Command = struct { kind: u32, a: u32 = 0, b: u32 = 0 };

pub const Header = struct {
    first: u32 = 0,
    kind: enum { p, b, i } = .i,
    parameters: u8 = 0,
    number: u32 = 0,
    is_idr: bool = false,
    is_reference: bool = false,
    poc_low: u32 = 0,
    poc_deltas: [2]i32 = .{ 0, 0 },
    spatial: bool = false,
    counts: [2]u32 = .{ 0, 0 },
    changes: [2][33][2]u32 = undefined,
    change_counts: [2]usize = .{ 0, 0 },
    shifts: [2]u5 = .{ 0, 0 },
    weights: [2][32][3]predict.Weight = undefined,
    is_long: bool = false,
    is_adaptive: bool = false,
    commands: [35]Command = undefined,
    command_count: usize = 0,
    table: u2 = 0,
    qp: i32 = 0,
    filter: u32 = 0,
    offsets: [2]i8 = .{ 0, 0 },

    pub fn listCount(h: *const Header) usize {
        return switch (h.kind) {
            .i => 0,
            .p => 1,
            .b => 2,
        };
    }

    fn startsPicture(h: *const Header, last: *const Header) bool {
        return h.number != last.number or h.parameters != last.parameters or h.is_idr != last.is_idr or
            h.is_reference != last.is_reference or h.poc_low != last.poc_low or h.poc_deltas[0] != last.poc_deltas[0];
    }
};

gpa: Allocator,
io: Io,
config: std.ArrayList(u8) = .empty,
length_size: u8 = 4,
unescaped: std.ArrayList(u8) = .empty,
sequences: [32]?*Sequence = @splat(null),
parameters: [256]?*Parameters = @splat(null),
sequence: Sequence = .{},
scales: Scales = undefined,
scaling: ?Scaling = null,
blocks: []Block = &.{},
pictures: std.ArrayList(*Picture) = .empty,
outputs: std.ArrayList(Output) = .empty,
current: ?*Picture = null,
blank: ?*Picture = null,
header: Header = .{},
last_id: u32 = 0,
last_slice: u32 = 0,
first_slice: u32 = 0,
previous_number: u32 = 0,
previous_poc: [2]i32 = .{ 0, 0 },
number_offset: i32 = 0,
time: i64 = 0,
end: i64 = 0,

pub fn init(gpa: Allocator, io: Io) Decoder {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(d: *Decoder) void {
    d.reset();
    for (d.sequences) |x| if (x) |s| d.gpa.destroy(s);
    for (d.parameters) |x| if (x) |p| d.gpa.destroy(p);
    d.config.deinit(d.gpa);
    d.unescaped.deinit(d.gpa);
    d.pictures.deinit(d.gpa);
    d.outputs.deinit(d.gpa);
    d.gpa.free(d.blocks);
}

pub fn reset(d: *Decoder) void {
    for (d.outputs.items) |o| o.frame.release();
    d.outputs.clearRetainingCapacity();
    if (d.current) |p| d.destroyPicture(p);
    d.current = null;
    d.dropPictures();
}

fn dropPictures(d: *Decoder) void {
    for (d.pictures.items) |p| d.destroyPicture(p);
    d.pictures.clearRetainingCapacity();
    if (d.blank) |p| d.destroyPicture(p);
    d.blank = null;
}

fn destroyPicture(d: *Decoder, p: *Picture) void {
    p.frame.release();
    d.gpa.destroy(p);
}

pub fn next(d: *Decoder) ?Output {
    return if (d.outputs.items.len > 0) d.outputs.orderedRemove(0) else null;
}

pub fn flush(d: *Decoder) Error!void {
    while (try d.show()) {}
    d.clean();
}

pub fn decode(d: *Decoder, config: []const u8, data: []const u8, time: i64, end: i64) Error!void {
    if (config.len > 0 and !std.mem.eql(u8, config, d.config.items)) {
        try d.configure(config);
        d.config.clearRetainingCapacity();
        try d.config.appendSlice(d.gpa, config);
    }
    d.time = time;
    d.end = end;
    var rest = data;
    while (rest.len > d.length_size) {
        const size = std.mem.readVarInt(u32, rest[0..d.length_size], .big);
        rest = rest[d.length_size..];
        if (size > rest.len) break;
        try d.unit(rest[0..size]);
        rest = rest[size..];
    }
    try d.finish();
}

fn configure(d: *Decoder, config: []const u8) Error!void {
    if (config.len < 7 or config[0] != 1) return error.InvalidH264;
    d.length_size = (config[4] & 3) + 1;
    var rest = config[5..];
    for ([2]u8{ 31, 255 }) |mask| {
        if (rest.len == 0) return error.InvalidH264;
        const count = rest[0] & mask;
        rest = rest[1..];
        for (0..count) |_| {
            if (rest.len < 2) return error.InvalidH264;
            const size = std.mem.readInt(u16, rest[0..2], .big);
            if (rest.len < size + 2) return error.InvalidH264;
            try d.unit(rest[2..][0..size]);
            rest = rest[size + 2 ..];
        }
    }
}

fn unit(d: *Decoder, data: []const u8) Error!void {
    if (data.len < 2) return;
    const kind = data[0] & 31;
    switch (kind) {
        1, 5, 7, 8 => {},
        else => return,
    }
    const out = &d.unescaped;
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(d.gpa, data.len + Bits.padding);
    var from: usize = 1;
    var at: usize = 3;
    while (at < data.len) {
        if (data[at] > 3) {
            at += 3;
        } else if (data[at] == 3 and data[at - 1] == 0 and data[at - 2] == 0) {
            out.appendSliceAssumeCapacity(data[from..at]);
            from = at + 1;
            at += 3;
        } else at += 1;
    }
    out.appendSliceAssumeCapacity(data[from..]);
    out.appendNTimesAssumeCapacity(0, Bits.padding);
    var bits: Bits = .init(out.items);
    switch (kind) {
        7 => try d.readSequence(&bits),
        8 => try d.readParameters(&bits),
        else => d.readSlice(&bits, kind == 5, data[0] >> 5 != 0) catch |err| switch (err) {
            error.InvalidH264 => {},
            else => |e| return e,
        },
    }
}

fn readScaling(bits: *Bits, out: *Scaling, fallback: *const Scaling, count: usize) void {
    for (0..count) |i| {
        const list: []u8 = if (i < 6) &out.small[i] else &out.large[i - 6];
        const default: []const u8 = if (i < 6) &default_scaling.small[i] else &default_scaling.large[i - 6];
        const scan: []const u8 = if (i < 6) &tables.zigzag_4x4 else &tables.zigzag_8x8;
        if (!bits.bit()) {
            @memcpy(list, if (i == 0 or i == 3) &fallback.small[i] else if (i < 6) &out.small[i - 1] else @as([]const u8, &fallback.large[i - 6]));
            continue;
        }
        var last: i32 = 8;
        var following: i32 = 8;
        for (scan, 0..) |to, j| {
            if (following != 0) {
                following = @mod(last +% bits.se(), 256);
                if (j == 0 and following == 0) {
                    @memcpy(list, default);
                    break;
                }
            }
            if (following != 0) last = following;
            list[to] = @intCast(last);
        }
    }
}

fn readSequence(d: *Decoder, bits: *Bits) Error!void {
    var s: Sequence = .{};
    s.profile = @intCast(bits.take(8));
    bits.skip(8);
    s.level = @intCast(bits.take(8));
    const id = bits.ue();
    if (id > 31) return error.InvalidH264;
    switch (s.profile) {
        100, 110, 122, 244, 44, 83, 86, 118, 128 => {
            if (bits.ue() != 1) return error.UnsupportedH264;
            if (bits.ue() != 0 or bits.ue() != 0) return error.UnsupportedH264;
            if (bits.bit()) return error.UnsupportedH264;
            s.has_scaling = bits.bit();
            if (s.has_scaling) readScaling(bits, &s.scaling, &default_scaling, 8);
        },
        66, 77, 88 => {},
        else => return error.UnsupportedH264,
    }
    const number_bits = bits.ue() +| 4;
    if (number_bits > 16) return error.InvalidH264;
    s.number_bits = @intCast(number_bits);
    s.poc_type = bits.ue();
    if (s.poc_type == 0) {
        const poc_bits = bits.ue() +| 4;
        if (poc_bits > 16) return error.InvalidH264;
        s.poc_bits = @intCast(poc_bits);
    } else if (s.poc_type == 1) {
        s.delta_always_zero = bits.bit();
        s.offset_unreferenced = bits.se();
        s.offset_bottom = bits.se();
        const length = bits.ue();
        if (length > 255) return error.InvalidH264;
        s.cycle_length = @intCast(length);
        for (s.cycle[0..length]) |*x| x.* = bits.se();
    } else if (s.poc_type != 2) return error.InvalidH264;
    s.max_refs = bits.ue();
    if (s.max_refs > 16) return error.InvalidH264;
    _ = bits.bit();
    s.columns = bits.ue() +| 1;
    s.rows = bits.ue() +| 1;
    s.frames_only = bits.bit();
    if (!s.frames_only) {
        s.rows *|= 2;
        if (bits.bit()) return error.UnsupportedH264;
    }
    if (s.columns > max_blocks or s.rows > max_blocks) return error.UnsupportedH264;
    s.direct_large = bits.bit();
    if (bits.bit()) {
        for (&s.crop) |*c| c.* = @as(u32, @min(bits.ue(), 1 << 16)) * 2;
        if (!s.frames_only) {
            s.crop[2] *= 2;
            s.crop[3] *= 2;
        }
        if (s.crop[0] + s.crop[1] >= s.columns * 16 or s.crop[2] + s.crop[3] >= s.rows * 16) return error.InvalidH264;
    }
    if (bits.overrun) return error.InvalidH264;
    if (bits.bit()) readUsability(bits, &s);
    if (d.sequences[id] == null) d.sequences[id] = try d.gpa.create(Sequence);
    d.sequences[id].?.* = s;
}

fn readUsability(bits: *Bits, s: *Sequence) void {
    if (bits.bit() and bits.take(8) == 255) bits.skip(32);
    if (bits.bit()) bits.skip(1);
    if (bits.bit()) {
        bits.skip(3);
        s.colors.full_range = bits.bit();
        if (bits.bit()) {
            bits.skip(16);
            s.colors.matrix = switch (bits.take(8)) {
                1 => .bt709,
                5, 6 => .bt601,
                9, 10 => .bt2020,
                else => .unknown,
            };
        }
    }
    if (bits.bit()) {
        _ = bits.ue();
        _ = bits.ue();
    }
    if (bits.bit()) bits.skip(65);
    var has_buffering = false;
    for (0..2) |_| if (bits.bit()) {
        has_buffering = true;
        const count = bits.ue() +| 1;
        bits.skip(8);
        for (0..@min(count, 32)) |_| {
            _ = bits.ue();
            _ = bits.ue();
            bits.skip(1);
        }
        bits.skip(20);
    };
    if (has_buffering) bits.skip(1);
    bits.skip(1);
    if (!bits.bit()) return;
    bits.skip(1);
    for (0..4) |_| _ = bits.ue();
    const reorder = bits.ue();
    if (!bits.overrun and reorder <= 16) s.reorder = reorder;
}

fn readParameters(d: *Decoder, bits: *Bits) Error!void {
    var p: Parameters = .{};
    const id = bits.ue();
    const sequence = bits.ue();
    if (id > 255 or sequence > 31) return error.InvalidH264;
    p.sequence = @intCast(sequence);
    p.cabac = bits.bit();
    p.has_field_order = bits.bit();
    if (bits.ue() != 0) return error.UnsupportedH264;
    for (&p.counts) |*c| {
        c.* = bits.ue() +| 1;
        if (c.* > 32) return error.InvalidH264;
    }
    p.weighted = bits.bit();
    p.weighted_mode = @intCast(bits.take(2));
    p.qp = 26 +| bits.se();
    _ = bits.se();
    const offset = bits.se();
    if (offset < -12 or offset > 12) return error.InvalidH264;
    p.qp_offsets = @splat(@intCast(offset));
    p.has_filter_control = bits.bit();
    p.constrained_intra = bits.bit();
    p.has_redundant = bits.bit();
    if (bits.overrun) return error.InvalidH264;
    if (bits.hasMore()) {
        p.wide = bits.bit();
        p.has_scaling = bits.bit();
        if (p.has_scaling) {
            const s = d.sequences[p.sequence] orelse return error.InvalidH264;
            readScaling(bits, &p.scaling, if (s.has_scaling) &s.scaling else &default_scaling, if (p.wide) 8 else 6);
        }
        const second = bits.se();
        if (second < -12 or second > 12) return error.InvalidH264;
        p.qp_offsets[1] = @intCast(second);
    }
    if (d.parameters[id] == null) d.parameters[id] = try d.gpa.create(Parameters);
    d.parameters[id].?.* = p;
}

fn readSlice(d: *Decoder, bits: *Bits, is_idr: bool, is_reference: bool) Error!void {
    var h: Header = .{ .is_idr = is_idr, .is_reference = is_reference };
    h.first = bits.ue();
    h.kind = switch (bits.ue() % 5) {
        0, 3 => .p,
        1 => .b,
        else => .i,
    };
    const id = bits.ue();
    if (id > 255) return error.InvalidH264;
    h.parameters = @intCast(id);
    const p = d.parameters[id] orelse return error.InvalidH264;
    const s = d.sequences[p.sequence] orelse return error.InvalidH264;
    h.number = bits.take(s.number_bits);
    if (!s.frames_only and bits.bit()) return error.UnsupportedH264;
    if (is_idr) _ = bits.ue();
    if (s.poc_type == 0) {
        h.poc_low = bits.take(s.poc_bits);
        if (p.has_field_order) h.poc_deltas[0] = bits.se();
    } else if (s.poc_type == 1 and !s.delta_always_zero) {
        h.poc_deltas[0] = bits.se();
        if (p.has_field_order) h.poc_deltas[1] = bits.se();
    }
    if (p.has_redundant and bits.ue() > 0) return;
    if (h.kind == .b) h.spatial = bits.bit();
    const lists = h.listCount();
    if (lists > 0) {
        @memcpy(h.counts[0..lists], p.counts[0..lists]);
        if (bits.bit()) for (h.counts[0..lists]) |*c| {
            c.* = bits.ue() +| 1;
            if (c.* > 32) return error.InvalidH264;
        };
    }
    for (0..lists) |list| {
        if (!bits.bit()) continue;
        while (true) {
            const kind = bits.ue();
            if (kind == 3) break;
            if (kind > 3 or h.change_counts[list] == 33) return error.InvalidH264;
            h.changes[list][h.change_counts[list]] = .{ kind, bits.ue() };
            h.change_counts[list] += 1;
        }
    }
    if ((h.kind == .p and p.weighted) or (h.kind == .b and p.weighted_mode == 1)) {
        for (&h.shifts) |*x| {
            const shift = bits.ue();
            if (shift > 7) return error.InvalidH264;
            x.* = @intCast(shift);
        }
        for (0..lists) |list| for (h.weights[list][0..h.counts[list]]) |*w| {
            w.* = .{ .{ .scale = @as(i32, 1) << h.shifts[0] }, .{ .scale = @as(i32, 1) << h.shifts[1] }, .{ .scale = @as(i32, 1) << h.shifts[1] } };
            if (bits.bit()) w[0] = readWeight(bits);
            if (bits.bit()) for (w[1..]) |*x| {
                x.* = readWeight(bits);
            };
        };
    }
    if (is_reference) {
        if (is_idr) {
            _ = bits.bit();
            h.is_long = bits.bit();
        } else {
            h.is_adaptive = bits.bit();
            if (h.is_adaptive) while (true) {
                var c: Command = .{ .kind = bits.ue() };
                if (c.kind == 0) break;
                if (c.kind > 6 or h.command_count == h.commands.len) return error.InvalidH264;
                if (c.kind != 5) c.a = bits.ue();
                if (c.kind == 3) c.b = bits.ue();
                h.commands[h.command_count] = c;
                h.command_count += 1;
            };
        }
    }
    if (p.cabac and h.kind != .i) {
        const table = bits.ue();
        if (table > 2) return error.InvalidH264;
        h.table = @intCast(table + 1);
    }
    h.qp = p.qp +| bits.se();
    if (h.qp < 0 or h.qp > 51) return error.InvalidH264;
    if (p.has_filter_control) {
        h.filter = bits.ue();
        if (h.filter > 2) return error.InvalidH264;
        if (h.filter != 1) for (&h.offsets) |*x| {
            const v = bits.se();
            if (v < -6 or v > 6) return error.InvalidH264;
            x.* = @intCast(v * 2);
        };
    }
    if (bits.overrun) return error.InvalidH264;

    if (d.current != null and h.startsPicture(&d.header)) try d.finish();
    if (d.current == null) try d.begin(&h, p, s);
    d.header = h;
    if (h.first >= d.blocks.len) return error.InvalidH264;
    d.last_slice +%= 1;
    var slice: Slice = .{ .d = d, .h = &d.header, .p = p, .s = &d.sequence, .picture = d.current.?, .bits = bits };
    try d.buildLists(&slice);
    slice.run();
}

fn readWeight(bits: *Bits) predict.Weight {
    const scale = bits.se();
    return .{ .scale = std.math.clamp(scale, -128, 127), .offset = std.math.clamp(bits.se(), -128, 127) };
}

fn createPicture(d: *Decoder) Error!*Picture {
    const s = &d.sequence;
    const p = try d.gpa.create(Picture);
    errdefer d.gpa.destroy(p);
    d.last_id +%= 1;
    p.* = .{ .frame = try Frame.create(d.gpa, s.columns * 16, s.rows * 16, d.blocks.len * @sizeOf(Motion)), .id = d.last_id };
    p.frame.colors = s.colors;
    if (s.crop[0] + s.crop[1] + s.crop[2] + s.crop[3] > 0) p.frame.crop(s.crop[0], s.crop[2], s.columns * 16 - s.crop[0] - s.crop[1], s.rows * 16 - s.crop[2] - s.crop[3]);
    return p;
}

fn begin(d: *Decoder, h: *const Header, p: *const Parameters, s: *const Sequence) Error!void {
    if (s.columns != d.sequence.columns or s.rows != d.sequence.rows or d.blocks.len == 0) {
        try d.flush();
        d.dropPictures();
        d.gpa.free(d.blocks);
        d.blocks = &.{};
        d.blocks = try d.gpa.alloc(Block, @as(usize, s.columns) * s.rows);
        @memset(d.blocks, .{});
    }
    d.sequence = s.*;
    const scaling = if (p.has_scaling) &p.scaling else &s.scaling;
    if (d.scaling == null or !std.meta.eql(d.scaling.?, scaling.*)) {
        d.scaling = scaling.*;
        d.scales = .init(scaling);
    }
    if (h.is_idr) {
        d.previous_number = 0;
    } else try d.fillGap(h.number);
    const picture = try d.createPicture();
    picture.number = h.number;
    picture.time = d.time;
    picture.end = d.end;
    picture.poc = d.orderOf(h);
    d.current = picture;
    d.first_slice = d.last_slice +% 1;
}

fn fillGap(d: *Decoder, number: u32) Error!void {
    const mask: u32 = @intCast(d.sequence.numberRange() - 1);
    if (number == d.previous_number or number == (d.previous_number +% 1) & mask) return;
    const source = for (0..d.pictures.items.len) |i| {
        const p = d.pictures.items[d.pictures.items.len - 1 - i];
        if (p.reference == .short) break p;
    } else return;
    var n = (d.previous_number +% 1) & mask;
    const missing = (number -% n) & mask;
    if (missing > 16) n = (number -% 16) & mask;
    while (n != number) : (n = (n +% 1) & mask) {
        const p = try d.gpa.create(Picture);
        p.* = .{ .frame = source.frame.retain(), .id = source.id, .poc = source.poc, .number = n };
        d.pictures.append(d.gpa, p) catch |err| {
            d.destroyPicture(p);
            return err;
        };
        d.slide(n);
        p.reference = .short;
        if (d.wraps(n)) d.number_offset +%= d.sequence.numberRange();
        d.previous_number = n;
    }
    d.clean();
}

fn wraps(d: *const Decoder, number: u32) bool {
    return d.previous_number > number;
}

fn orderOf(d: *Decoder, h: *const Header) i32 {
    const s = &d.sequence;
    if (s.poc_type == 0) {
        if (h.is_idr) d.previous_poc = .{ 0, 0 };
        const range = @as(i32, 1) << @intCast(s.poc_bits);
        const low: i32 = @intCast(h.poc_low);
        var high = d.previous_poc[0];
        if (low < d.previous_poc[1] and d.previous_poc[1] - low >= @divExact(range, 2)) high +%= range else if (low > d.previous_poc[1] and low - d.previous_poc[1] > @divExact(range, 2)) high -%= range;
        if (h.is_reference) d.previous_poc = .{ high, low };
        const top = high +% low;
        return @min(top, top +% h.poc_deltas[0]);
    }
    if (h.is_idr) d.number_offset = 0 else if (d.wraps(h.number)) d.number_offset +%= s.numberRange();
    var number = d.number_offset +% @as(i32, @intCast(h.number));
    if (s.poc_type == 2) return if (h.is_idr) 0 else 2 *% number -% @intFromBool(!h.is_reference);
    if (s.cycle_length == 0) number = 0;
    if (!h.is_reference and number > 0) number -= 1;
    var expected: i32 = 0;
    if (number > 0) {
        var whole: i32 = 0;
        for (s.cycle[0..s.cycle_length]) |x| whole +%= x;
        const length: i32 = s.cycle_length;
        expected = @divTrunc(number - 1, length) *% whole;
        for (s.cycle[0..@intCast(@rem(number - 1, length) + 1)]) |x| expected +%= x;
    }
    if (!h.is_reference) expected +%= s.offset_unreferenced;
    const top = expected +% h.poc_deltas[0];
    return @min(top, top +% s.offset_bottom +% h.poc_deltas[1]);
}

fn numberOf(d: *const Decoder, p: *const Picture, current: u32) i32 {
    const n: i32 = @intCast(p.number);
    return if (p.number > current) n - d.sequence.numberRange() else n;
}

fn buildLists(d: *Decoder, slice: *Slice) Error!void {
    const h = slice.h;
    if (h.kind == .i) return;
    var short: [40]*Picture = undefined;
    var long: [40]*Picture = undefined;
    var short_count: usize = 0;
    var long_count: usize = 0;
    for (d.pictures.items) |p| switch (p.reference) {
        .none => {},
        .short => if (short_count < short.len) {
            short[short_count] = p;
            short_count += 1;
        },
        .long => if (long_count < long.len) {
            long[long_count] = p;
            long_count += 1;
        },
    };
    std.mem.sort(*Picture, long[0..long_count], {}, struct {
        fn less(_: void, a: *Picture, b: *Picture) bool {
            return a.long < b.long;
        }
    }.less);
    const Order = struct {
        d: *const Decoder,
        number: u32,
        poc: i32,
        kind: enum { number, before, after },

        fn less(o: @This(), a: *Picture, b: *Picture) bool {
            if (o.kind == .number) return o.d.numberOf(a, o.number) > o.d.numberOf(b, o.number);
            const a_first = (a.poc < o.poc) == (o.kind == .before);
            const b_first = (b.poc < o.poc) == (o.kind == .before);
            if (a_first != b_first) return a_first;
            return if (a.poc < o.poc) a.poc > b.poc else a.poc < b.poc;
        }
    };
    const poc = slice.picture.poc;
    var lists: [2][34]?*Picture = @splat(@splat(null));
    for (0..h.listCount()) |list| {
        const kind: @FieldType(Order, "kind") = if (h.kind == .p) .number else if (list == 0) .before else .after;
        std.mem.sort(*Picture, short[0..short_count], Order{ .d = d, .number = h.number, .poc = poc, .kind = kind }, Order.less);
        var n: usize = 0;
        for ([2][]*Picture{ short[0..short_count], long[0..long_count] }) |from| for (from) |p| {
            if (n == 32) break;
            lists[list][n] = p;
            n += 1;
        };
        if (list == 1 and n > 1 and std.mem.eql(?*Picture, &lists[0], &lists[1])) std.mem.swap(?*Picture, &lists[1][0], &lists[1][1]);
    }
    for (0..h.listCount()) |list| {
        const count = h.counts[list];
        @memset(lists[list][count..], null);
        const range = d.sequence.numberRange();
        var number: i32 = @intCast(h.number);
        for (h.changes[list][0..h.change_counts[list]], 0..) |change, i| {
            if (i >= count) break;
            var found: ?*Picture = null;
            if (change[0] == 2) {
                for (long[0..long_count]) |p| if (p.long == change[1]) {
                    found = p;
                };
            } else {
                const by: i32 = @intCast(@min(change[1], @as(u32, @intCast(range))) + 1);
                number = @mod(if (change[0] == 0) number - by else number + by, range);
                const wanted = if (number > h.number) number - range else number;
                for (short[0..short_count]) |p| if (d.numberOf(p, h.number) == wanted) {
                    found = p;
                };
            }
            const p = found orelse continue;
            var at = i;
            while (at < count and lists[list][at] != p) at += 1;
            while (at > i) : (at -= 1) lists[list][at] = lists[list][at - 1];
            lists[list][i] = p;
        }
        for (slice.lists[list][0..count], lists[list][0..count]) |*to, from| to.* = from orelse try d.substitute(poc);
    }
}

fn substitute(d: *Decoder, poc: i32) Error!*Picture {
    var best: ?*Picture = null;
    for (d.pictures.items) |p| if (p.reference != .none and (best == null or @abs(p.poc -% poc) < @abs(best.?.poc -% poc))) {
        best = p;
    };
    if (best) |p| return p;
    if (d.blank == null) {
        const p = try d.createPicture();
        @memset(p.frame.data, 128);
        @memset(p.motion(), .{});
        d.blank = p;
    }
    return d.blank.?;
}

fn slide(d: *Decoder, current: u32) void {
    while (true) {
        var count: u32 = 0;
        var oldest: ?*Picture = null;
        for (d.pictures.items) |p| {
            if (p.reference == .none) continue;
            count += 1;
            if (p.reference == .short and (oldest == null or d.numberOf(p, current) < d.numberOf(oldest.?, current))) oldest = p;
        }
        if (count < @max(1, d.sequence.max_refs)) return;
        (oldest orelse return).reference = .none;
    }
}

fn finish(d: *Decoder) Error!void {
    const p = d.current orelse return;
    d.current = null;
    var owned = true;
    errdefer if (owned) d.destroyPicture(p);
    const h = &d.header;
    d.conceal(p);
    d.smooth(p);

    var starts_over = h.is_idr;
    d.previous_number = h.number;
    if (h.is_reference) {
        if (h.is_idr) {
            for (d.pictures.items) |x| x.reference = .none;
            p.reference = if (h.is_long) .long else .short;
        } else {
            if (h.is_adaptive) starts_over = d.mark(p, h) else d.slide(h.number);
            if (p.reference == .none) p.reference = .short;
        }
    }
    if (starts_over) {
        while (try d.show()) {}
        if (!h.is_idr) {
            d.previous_poc = .{ 0, 0 };
            d.previous_number = 0;
            d.number_offset = 0;
            p.number = 0;
            p.poc = 0;
        }
    }
    p.waiting = true;
    try d.pictures.append(d.gpa, p);
    owned = false;
    while (d.waitingCount() > d.sequence.delay()) _ = try d.show();
    d.clean();
}

fn mark(d: *Decoder, current: *Picture, h: *const Header) bool {
    var starts_over = false;
    for (h.commands[0..h.command_count]) |c| switch (c.kind) {
        1, 3 => {
            const wanted = @as(i64, h.number) - c.a - 1;
            for (d.pictures.items) |p| if (p.reference == .short and d.numberOf(p, h.number) == wanted) {
                if (c.kind == 3) {
                    d.dropLong(c.b);
                    p.reference = .long;
                    p.long = c.b;
                } else p.reference = .none;
                break;
            };
        },
        2 => d.dropLong(c.a),
        4 => for (d.pictures.items) |p| {
            if (p.reference == .long and p.long >= c.a) p.reference = .none;
        },
        5 => {
            for (d.pictures.items) |p| p.reference = .none;
            starts_over = true;
        },
        6 => {
            d.dropLong(c.a);
            current.reference = .long;
            current.long = c.a;
        },
        else => {},
    };
    var count: usize = 0;
    for (d.pictures.items) |p| count += @intFromBool(p.reference != .none);
    if (count > 16) d.slide(h.number);
    return starts_over;
}

fn dropLong(d: *Decoder, index: u32) void {
    for (d.pictures.items) |p| if (p.reference == .long and p.long == index) {
        p.reference = .none;
    };
}

fn waitingCount(d: *const Decoder) usize {
    var n: usize = 0;
    for (d.pictures.items) |p| n += @intFromBool(p.waiting);
    return n;
}

fn show(d: *Decoder) Error!bool {
    var first: ?*Picture = null;
    for (d.pictures.items) |p| if (p.waiting and (first == null or p.poc < first.?.poc)) {
        first = p;
    };
    const p = first orelse return false;
    try d.outputs.append(d.gpa, .{ .frame = p.frame.retain(), .time = p.time, .end = p.end });
    p.waiting = false;
    return true;
}

fn clean(d: *Decoder) void {
    var i: usize = 0;
    while (i < d.pictures.items.len) {
        const p = d.pictures.items[i];
        if (p.waiting or p.reference != .none) {
            i += 1;
            continue;
        }
        d.destroyPicture(p);
        _ = d.pictures.orderedRemove(i);
    }
}

fn conceal(d: *Decoder, p: *Picture) void {
    const source = for (0..d.pictures.items.len) |i| {
        const x = d.pictures.items[d.pictures.items.len - 1 - i];
        if (x.reference != .none) break x;
    } else null;
    for (d.blocks, 0..) |*b, i| {
        if (b.slice -% d.first_slice <= d.last_slice -% d.first_slice) continue;
        b.* = .{ .slice = 0, .filter = .off };
        p.motion()[i] = .{};
        const x = i % d.sequence.columns;
        const y = i / d.sequence.columns;
        for (0..3) |plane| {
            const n: usize = if (plane == 0) 16 else 8;
            const stride = planeOf(p.frame, plane).stride;
            const at = y * n * stride + x * n;
            for (0..n) |row| {
                const to = planeOf(p.frame, plane).data[at + row * stride ..][0..n];
                if (source) |s| @memcpy(to, planeOf(s.frame, plane).data[at + row * stride ..][0..n]) else @memset(to, 128);
            }
        }
    }
}

pub const View = struct { data: [*]u8, stride: usize };

pub fn planeOf(f: *const Frame, plane: usize) View {
    const luma = f.data.len * 2 / 3;
    return switch (plane) {
        0 => .{ .data = f.data.ptr, .stride = f.planes[0].stride },
        1 => .{ .data = f.data.ptr + luma, .stride = f.planes[1].stride },
        else => .{ .data = f.data.ptr + luma + luma / 4, .stride = f.planes[1].stride },
    };
}

fn strengthsOf(pb: *const Block, pm: *const Motion, qb: *const Block, qm: *const Motion, comptime vertical: bool, edge: usize) filter.Strengths {
    if (edge == 0 and (pb.isIntra() or qb.isIntra())) return @splat(4);
    if (qb.isIntra()) return @splat(3);
    var out: filter.Strengths = undefined;
    for (&out, 0..) |*o, i| {
        const q = if (vertical) i * 4 + edge else edge * 4 + i;
        const p = if (edge > 0) (if (vertical) q - 1 else q - 4) else if (vertical) q + 3 else q + 12;
        o.* = if ((pb.coded >> @intCast(p) | qb.coded >> @intCast(q)) & 1 != 0) 2 else @intFromBool(differs(pm, p, qm, q));
    }
    return out;
}

fn differs(a: *const Motion, p: usize, b: *const Motion, q: usize) bool {
    const pe = quarterOf(p);
    const qe = quarterOf(q);
    const a0 = a.id[0][pe];
    const a1 = a.id[1][pe];
    const b0 = b.id[0][qe];
    const b1 = b.id[1][qe];
    const straight = a0 == b0 and a1 == b1;
    const crossed = a0 == b1 and a1 == b0;
    if (straight and !a.mv[0][p].isFar(b.mv[0][q]) and !a.mv[1][p].isFar(b.mv[1][q])) return false;
    if (crossed and !a.mv[0][p].isFar(b.mv[1][q]) and !a.mv[1][p].isFar(b.mv[0][q])) return false;
    return true;
}

fn smooth(d: *Decoder, picture: *Picture) void {
    const columns = d.sequence.columns;
    const motion = picture.motion();
    const planes = [3]View{ planeOf(picture.frame, 0), planeOf(picture.frame, 1), planeOf(picture.frame, 2) };
    for (d.blocks, 0..) |*b, i| {
        if (b.filter == .off) continue;
        const x = i % columns;
        const y = i / columns;
        const inner = b.isIntra() or b.coded != 0 or !b.uniform;
        inline for ([2]bool{ true, false }) |vertical| {
            const at = if (vertical) x else y;
            const step: usize = if (vertical) 1 else columns;
            for (0..4) |edge| {
                var p = i;
                if (edge == 0) {
                    if (at == 0) continue;
                    p = i - step;
                    if (b.filter == .inside and d.blocks[p].slice != b.slice) continue;
                } else {
                    if (!inner) break;
                    if (b.wide and edge & 1 != 0) continue;
                }
                const pb = &d.blocks[p];
                const strengths = strengthsOf(pb, &motion[p], b, &motion[i], vertical, edge);
                if (@as(u32, @bitCast(strengths)) == 0) continue;
                const luma = planes[0];
                filter.luma(luma.data + (y * luma.stride + x) * 16 + edge * 4 * @as(usize, if (vertical) 1 else luma.stride), luma.stride, vertical, strengths, (@as(u32, pb.qp) + b.qp + 1) >> 1, b.offsets);
                if (edge & 1 != 0) continue;
                for (planes[1..], 0..) |plane, c| {
                    const qp = (@as(u32, pb.chromaQp(c)) + b.chromaQp(c) + 1) >> 1;
                    filter.chroma(plane.data + (y * plane.stride + x) * 8 + edge * 2 * @as(usize, if (vertical) 1 else plane.stride), plane.stride, vertical, strengths, qp, b.offsets);
                }
            }
        }
    }
}

test "frames match those of FFmpeg, and damaged ones do no harm" {
    const Mp4 = @import("../Mp4.zig");
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(1);
    for (0..40) |round| {
        var m: Mp4 = .{ .complete = true };
        defer m.deinit(gpa);
        try m.push(gpa, @embedFile("../test.mp4"));
        var d: Decoder = .init(gpa, std.testing.io);
        defer d.deinit();
        var crc: std.hash.Crc32 = .init();
        var last: i64 = -1;
        var track: Mp4.Track = .{};
        while (try m.next(gpa)) |event| switch (event) {
            .info => |info| for (info.all()) |t| if (t.codec == .h264) {
                track = t;
            },
            .packet => |p| if (p.track == track.number) {
                const data = try gpa.dupe(u8, p.data);
                defer gpa.free(data);
                if (round > 0) for (0..3) |_| {
                    data[random.random().uintLessThan(usize, data.len)] = random.random().int(u8);
                };
                d.decode(if (p.is_key) track.config else &.{}, data, p.time + p.shift, 0) catch |err| if (round == 0 or err == error.OutOfMemory) return err;
            },
        };
        try d.flush();
        while (d.next()) |o| {
            defer o.frame.release();
            if (round > 0) continue;
            try std.testing.expect(o.time > last);
            last = o.time;
            for (o.frame.planes) |plane| for (0..plane.height) |y| crc.update(plane.data[y * plane.stride ..][0..plane.width]);
        }
        if (round == 0) try std.testing.expectEqual(0x92528de7, crc.final());
    }
}

test "sequences with huge numbers are refused" {
    const long = @as([31]u8, @splat('0')) ++ @as([32]u8, @splat('1'));
    const start = "0100001000000000000111101";
    for ([_][]const u8{
        start ++ long,
        start ++ "1" ++ "1" ++ long,
        start ++ "1" ++ "011" ++ "1" ++ "0" ++ "1" ++ "1" ++ "1" ++ "1" ++ "1" ++ long ++ long ++ long ++ long,
    }) |bits| {
        var config = [_]u8{ 1, 66, 0, 30, 0xFF, 0xE1, 0, 60, 0x67 } ++ @as([60]u8, @splat(0));
        for (bits, 0..) |c, i| if (c == '1') {
            config[9 + i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
        };
        var d: Decoder = .init(std.testing.allocator, std.testing.io);
        defer d.deinit();
        try std.testing.expectError(error.InvalidH264, d.decode(&config, &.{}, 0, 0));
    }
}
