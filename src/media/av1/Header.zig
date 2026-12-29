const std = @import("std");
const Header = @This();

pub const Error = error{ InvalidAv1, UnsupportedAv1 };

pub const Bits = struct {
    data: []const u8,
    at: usize = 0,

    pub fn take(b: *Bits, n: u6) Error!u32 {
        var v: u32 = 0;
        for (0..n) |_| {
            if (b.at / 8 >= b.data.len) return error.InvalidAv1;
            v = v << 1 | (b.data[b.at / 8] >> @intCast(7 - b.at % 8) & 1);
            b.at += 1;
        }
        return v;
    }

    pub fn flag(b: *Bits) Error!bool {
        return try b.take(1) != 0;
    }

    fn signed(b: *Bits, n: u5) Error!i32 {
        const v: i32 = @intCast(try b.take(n));
        return if (v >> (n - 1) != 0) v - (@as(i32, 1) << n) else v;
    }

    fn variable(b: *Bits) Error!void {
        var zeros: u6 = 0;
        while (!try b.flag()) zeros += if (zeros == 32) return error.InvalidAv1 else 1;
        if (zeros < 32) _ = try b.take(zeros);
    }

    fn below(b: *Bits, n: u32) Error!u32 {
        const len: u5 = @intCast(std.math.log2_int(u32, n) + 1);
        const short = (@as(u32, 1) << len) - n;
        const v = try b.take(len - 1);
        return if (v < short) v else (v << 1) - short + try b.take(1);
    }

    pub fn alignByte(b: *Bits) void {
        b.at = std.mem.alignForward(usize, b.at, 8);
    }

    pub fn rest(b: *const Bits) []const u8 {
        return b.data[@min(b.data.len, (b.at + 7) / 8)..];
    }
};

pub const Sequence = struct {
    profile: u3 = 0,
    reduced: bool = false,
    has_decoder_model: bool = false,
    equal_interval: bool = false,
    removal_time_bits: u6 = 0,
    presentation_time_bits: u6 = 0,
    operating_points: [32]OperatingPoint = @splat(.{}),
    operating_point_count: u6 = 1,
    width_bits: u5 = 0,
    height_bits: u5 = 0,
    width: u32 = 0,
    height: u32 = 0,
    id_bits: u6 = 0,
    has_wide_blocks: bool = false,
    filters_intra: bool = false,
    filters_edges: bool = false,
    order_bits: u4 = 0,
    screen_content: ?bool = null,
    integer_vectors: ?bool = null,
    has_superres: bool = false,
    has_cdef: bool = false,
    has_restoration: bool = false,
    has_grain: bool = false,
    depth: u4 = 8,
    is_gray: bool = false,
    half_x: u1 = 1,
    half_y: u1 = 1,
    primaries: u8 = 2,
    transfer: u8 = 2,
    matrix: u8 = 2,
    full_range: bool = false,
    separate_uv_delta: bool = false,

    pub const OperatingPoint = struct {
        layers: u16 = 0,
        has_model: bool = false,

        pub fn includes(p: OperatingPoint, layer: Layer) bool {
            return p.layers == 0 or (p.layers >> layer.temporal & 1 != 0 and p.layers >> (@as(u4, layer.spatial) + 8) & 1 != 0);
        }
    };

    pub fn planes(s: *const Sequence) u2 {
        return if (s.is_gray) 1 else 3;
    }

    pub fn chromaSize(s: *const Sequence, w: usize, h: usize) [2]usize {
        return .{ (w + s.half_x) >> s.half_x, (h + s.half_y) >> s.half_y };
    }

    pub fn parse(data: []const u8) Error!Sequence {
        var b: Bits = .{ .data = data };
        var s: Sequence = .{};
        s.profile = @intCast(try b.take(3));
        if (s.profile > 2) return error.UnsupportedAv1;
        _ = try b.flag();
        s.reduced = try b.flag();
        if (s.reduced) _ = try b.take(5) else try s.parseTiming(&b);
        s.width_bits = @intCast(try b.take(4) + 1);
        s.height_bits = @intCast(try b.take(4) + 1);
        s.width = try b.take(s.width_bits) + 1;
        s.height = try b.take(s.height_bits) + 1;
        if (!s.reduced and try b.flag()) {
            const delta_id_bits = try b.take(4) + 2;
            s.id_bits = @intCast(try b.take(3) + delta_id_bits + 1);
            if (s.id_bits > 16) return error.InvalidAv1;
        }
        s.has_wide_blocks = try b.flag();
        s.filters_intra = try b.flag();
        s.filters_edges = try b.flag();
        if (!s.reduced) try s.parseTools(&b);
        s.has_superres = try b.flag();
        s.has_cdef = try b.flag();
        s.has_restoration = try b.flag();
        try s.parseColors(&b);
        s.has_grain = try b.flag();
        return s;
    }

    fn parseTiming(s: *Sequence, b: *Bits) Error!void {
        var delay_bits: u6 = 0;
        if (try b.flag()) {
            _ = try b.take(32);
            _ = try b.take(32);
            s.equal_interval = try b.flag();
            if (s.equal_interval) try b.variable();
            s.has_decoder_model = try b.flag();
            if (s.has_decoder_model) {
                delay_bits = @intCast(try b.take(5) + 1);
                _ = try b.take(32);
                s.removal_time_bits = @intCast(try b.take(5) + 1);
                s.presentation_time_bits = @intCast(try b.take(5) + 1);
            }
        }
        const has_delay = try b.flag();
        s.operating_point_count = @intCast(try b.take(5) + 1);
        for (s.operating_points[0..s.operating_point_count]) |*point| {
            point.layers = @intCast(try b.take(12));
            if (try b.take(5) > 7) _ = try b.flag();
            if (s.has_decoder_model) {
                point.has_model = try b.flag();
                if (point.has_model) {
                    _ = try b.take(delay_bits);
                    _ = try b.take(delay_bits);
                    _ = try b.flag();
                }
            }
            if (has_delay and try b.flag()) _ = try b.take(4);
        }
    }

    fn parseTools(s: *Sequence, b: *Bits) Error!void {
        _ = try b.take(4);
        const has_order = try b.flag();
        if (has_order) _ = try b.take(2);
        if (!try b.flag()) s.screen_content = try b.flag();
        if (s.screen_content orelse true) {
            if (!try b.flag()) s.integer_vectors = try b.flag();
        }
        if (has_order) s.order_bits = @intCast(try b.take(3) + 1);
    }

    fn parseColors(s: *Sequence, b: *Bits) Error!void {
        const is_high = try b.flag();
        s.depth = if (!is_high) 8 else if (s.profile == 2 and try b.flag()) 12 else 10;
        s.is_gray = s.profile != 1 and try b.flag();
        if (try b.flag()) {
            s.primaries = @intCast(try b.take(8));
            s.transfer = @intCast(try b.take(8));
            s.matrix = @intCast(try b.take(8));
        }
        if (s.is_gray) {
            s.full_range = try b.flag();
            return;
        }
        if (s.primaries == 1 and s.transfer == 13 and s.matrix == 0) {
            if (s.profile == 0 or (s.profile == 2 and s.depth != 12)) return error.InvalidAv1;
            s.full_range = true;
            s.half_x = 0;
            s.half_y = 0;
        } else {
            s.full_range = try b.flag();
            switch (s.profile) {
                0 => {},
                1 => {
                    s.half_x = 0;
                    s.half_y = 0;
                },
                else => if (s.depth == 12) {
                    s.half_x = @intCast(try b.take(1));
                    s.half_y = if (s.half_x == 1) @intCast(try b.take(1)) else 0;
                } else {
                    s.half_y = 0;
                },
            }
            if (s.half_x == 1 and s.half_y == 1) _ = try b.take(2);
        }
        if (s.matrix == 0 and s.half_x == 1) return error.InvalidAv1;
        s.separate_uv_delta = try b.flag();
    }
};

pub const Restoration = enum { none, wiener, self_guided, switchable };

pub const Segment = struct {
    delta_q: i32 = 0,
    delta_lf: [4]i32 = @splat(0),
    reference: ?u3 = null,
    skip: bool = false,
    global: bool = false,
};

pub const Point = struct { value: u8, scaling: u8 };

pub const Grain = struct {
    seed: u16 = 0,
    counts: [3]u5 = @splat(0),
    points: [3][15]Point = undefined,
    from_luma: bool = false,
    scaling_shift: u5 = 8,
    lag: u2 = 0,
    coefficients: [3][25]i32 = @splat(@splat(0)),
    coefficient_shift: u5 = 6,
    scale_shift: u5 = 0,
    mult: [2]i32 = @splat(0),
    luma_mult: [2]i32 = @splat(0),
    offset: [2]i32 = @splat(0),
    overlaps: bool = false,
    clips: bool = false,
};

is_showable: bool = true,
adapts: bool = true,
screen_content: bool = false,
block_copy: bool = false,
width: u32 = 0,
upscaled_width: u32 = 0,
height: u32 = 0,
denominator: u5 = 8,
columns: u32 = 0,
rows: u32 = 0,
tile_columns: [65]u32 = @splat(0),
tile_rows: [65]u32 = @splat(0),
tile_column_count: u32 = 0,
tile_row_count: u32 = 0,
tile_bits: u6 = 0,
tile_size_bytes: u3 = 4,
quantizer: u8 = 0,
quantizer_deltas: [3][2]i32 = @splat(@splat(0)),
matrices: ?[3]u4 = null,
has_segments: bool = false,
segments: [8]Segment = @splat(.{}),
segment_before_skip: bool = false,
last_segment: u8 = 0,
delta_q_shift: ?u2 = null,
delta_lf_shift: ?u2 = null,
delta_lf_multi: bool = false,
lossless: [8]bool = @splat(false),
is_lossless: bool = false,
levels: [4]u6 = @splat(0),
sharpness: u3 = 0,
reference_delta: i32 = 0,
cdef_damping: u3 = 3,
cdef_bits: u2 = 0,
cdef_strengths: [8][2][2]u5 = @splat(@splat(@splat(0))),
restoration: [3]Restoration = @splat(.none),
restoration_shift: [2]u4 = @splat(6),
selects_tx: bool = false,
reduced_tx: bool = false,
grain: ?Grain = null,

pub fn isUpscaled(h: *const Header) bool {
    return h.width != h.upscaled_width;
}

pub fn segmentQuantizer(h: *const Header, segment: usize, base: i32) u8 {
    return if (h.has_segments) @intCast(std.math.clamp(base + h.segments[segment].delta_q, 0, 255)) else @intCast(base);
}

pub fn parse(b: *Bits, s: *const Sequence, layer: Layer) Error!Header {
    var h: Header = .{};
    var is_shown_key = true;
    var resilient = true;
    if (!s.reduced) {
        if (try b.flag()) return error.UnsupportedAv1;
        const kind = try b.take(2);
        if (kind == 1 or kind == 3) return error.UnsupportedAv1;
        const shows = try b.flag();
        is_shown_key = kind == 0 and shows;
        if (shows and s.has_decoder_model and !s.equal_interval) _ = try b.take(s.presentation_time_bits);
        h.is_showable = shows or try b.flag();
        resilient = is_shown_key or try b.flag();
    }
    h.adapts = !try b.flag();
    h.screen_content = s.screen_content orelse try b.flag();
    if (h.screen_content and s.integer_vectors == null) _ = try b.flag();
    if (s.id_bits > 0) _ = try b.take(s.id_bits);
    const overrides_size = !s.reduced and try b.flag();
    _ = try b.take(s.order_bits);
    if (s.has_decoder_model and try b.flag()) {
        for (s.operating_points[0..s.operating_point_count]) |point| {
            if (point.has_model and point.includes(layer)) _ = try b.take(s.removal_time_bits);
        }
    }
    const refresh = if (is_shown_key) 0xFF else try b.take(8);
    if (refresh != 0xFF and resilient and s.order_bits > 0) {
        for (0..8) |_| _ = try b.take(s.order_bits);
    }
    try h.parseSize(b, s, overrides_size);
    if (h.screen_content and !h.isUpscaled()) h.block_copy = try b.flag();
    if (!s.reduced and h.adapts) _ = try b.flag();
    try h.parseTiles(b, s);
    try h.parseQuantizers(b, s);
    try h.parseSegments(b);
    try h.parseDeltas(b);
    h.findLossless();
    try h.parseLoopFilter(b, s);
    try h.parseCdef(b, s);
    try h.parseRestoration(b, s);
    h.selects_tx = !h.is_lossless and try b.flag();
    h.reduced_tx = try b.flag();
    if (s.has_grain) try h.parseGrain(b, s);
    return h;
}

pub const Layer = struct { temporal: u3 = 0, spatial: u2 = 0 };

fn parseSize(h: *Header, b: *Bits, s: *const Sequence, overrides: bool) Error!void {
    h.upscaled_width = if (overrides) try b.take(s.width_bits) + 1 else s.width;
    h.height = if (overrides) try b.take(s.height_bits) + 1 else s.height;
    if (h.upscaled_width > s.width or h.height > s.height) return error.InvalidAv1;
    if (s.has_superres and try b.flag()) h.denominator = @intCast(try b.take(3) + 9);
    h.width = @max((h.upscaled_width * 8 + h.denominator / 2) / h.denominator, @min(16, h.upscaled_width));
    h.columns = (h.width + 7) / 8 * 2;
    h.rows = (h.height + 7) / 8 * 2;
    if (try b.flag()) _ = try b.take(32);
}

fn logOf(size: u32, target: u32) u5 {
    var k: u5 = 0;
    while (size << k < target) k += 1;
    return k;
}

fn parseTiles(h: *Header, b: *Bits, s: *const Sequence) Error!void {
    const shift: u5 = if (s.has_wide_blocks) 5 else 4;
    const across = (h.columns + (@as(u32, 1) << shift) - 1) >> shift;
    const down = (h.rows + (@as(u32, 1) << shift) - 1) >> shift;
    const widest = @as(u32, 4096) >> (shift + 2);
    const largest = @as(u32, 4096 * 2304) >> (2 * (shift + 2));
    const least_columns = logOf(widest, across);
    const least = @max(least_columns, logOf(largest, across * down));
    var log_columns: u5 = 0;
    var log_rows: u5 = 0;
    if (try b.flag()) {
        log_columns = least_columns;
        while (log_columns < logOf(1, @min(across, 64)) and try b.flag()) log_columns += 1;
        h.tile_column_count = spread(&h.tile_columns, across, log_columns, shift);
        log_rows = least -| log_columns;
        while (log_rows < logOf(1, @min(down, 64)) and try b.flag()) log_rows += 1;
        h.tile_row_count = spread(&h.tile_rows, down, log_rows, shift);
    } else {
        var widest_tile: u32 = 0;
        h.tile_column_count = try listTiles(b, &h.tile_columns, across, widest, shift, &widest_tile);
        log_columns = logOf(1, h.tile_column_count);
        const area = if (least > 0) (across * down) >> (least + 1) else across * down;
        var tallest_tile: u32 = 0;
        h.tile_row_count = try listTiles(b, &h.tile_rows, down, @max(area / widest_tile, 1), shift, &tallest_tile);
        log_rows = logOf(1, h.tile_row_count);
    }
    h.tile_columns[h.tile_column_count] = h.columns;
    h.tile_rows[h.tile_row_count] = h.rows;
    h.tile_bits = @as(u6, log_columns) + log_rows;
    if (h.tile_bits > 0) {
        _ = try b.take(h.tile_bits);
        h.tile_size_bytes = @intCast(try b.take(2) + 1);
    }
}

fn spread(starts: *[65]u32, count: u32, log: u5, shift: u5) u32 {
    const step = (count + (@as(u32, 1) << log) - 1) >> log;
    var n: u32 = 0;
    var at: u32 = 0;
    while (at < count) : (at += step) {
        starts[n] = at << shift;
        n += 1;
    }
    return n;
}

fn listTiles(b: *Bits, starts: *[65]u32, count: u32, limit: u32, shift: u5, largest: *u32) Error!u32 {
    var n: u32 = 0;
    var at: u32 = 0;
    while (at < count) {
        if (n == 64) return error.InvalidAv1;
        starts[n] = at << shift;
        const size = try b.below(@min(count - at, limit)) + 1;
        largest.* = @max(largest.*, size);
        at += size;
        n += 1;
    }
    return n;
}

fn deltaOf(b: *Bits) Error!i32 {
    return if (try b.flag()) try b.signed(7) else 0;
}

fn parseQuantizers(h: *Header, b: *Bits, s: *const Sequence) Error!void {
    h.quantizer = @intCast(try b.take(8));
    const d = &h.quantizer_deltas;
    d[0][0] = try deltaOf(b);
    if (!s.is_gray) {
        const differs = s.separate_uv_delta and try b.flag();
        d[1] = .{ try deltaOf(b), try deltaOf(b) };
        d[2] = if (differs) .{ try deltaOf(b), try deltaOf(b) } else d[1];
    }
    if (!try b.flag()) return;
    const y: u4 = @intCast(try b.take(4));
    const u: u4 = @intCast(try b.take(4));
    h.matrices = .{ y, u, if (s.separate_uv_delta) @intCast(try b.take(4)) else u };
}

fn parseSegments(h: *Header, b: *Bits) Error!void {
    h.has_segments = try b.flag();
    if (!h.has_segments) return;
    for (&h.segments, 0..) |*segment, i| {
        for (0..8) |feature| {
            if (!try b.flag()) continue;
            h.last_segment = @intCast(i);
            if (feature >= 5) h.segment_before_skip = true;
            switch (feature) {
                0 => segment.delta_q = std.math.clamp(try b.signed(9), -255, 255),
                1...4 => segment.delta_lf[feature - 1] = std.math.clamp(try b.signed(7), -63, 63),
                5 => segment.reference = @intCast(try b.take(3)),
                6 => segment.skip = true,
                else => segment.global = true,
            }
        }
    }
}

fn parseDeltas(h: *Header, b: *Bits) Error!void {
    if (h.quantizer == 0 or !try b.flag()) return;
    h.delta_q_shift = @intCast(try b.take(2));
    if (h.block_copy or !try b.flag()) return;
    h.delta_lf_shift = @intCast(try b.take(2));
    h.delta_lf_multi = try b.flag();
}

fn findLossless(h: *Header) void {
    var has_delta = false;
    for (h.quantizer_deltas) |pair| for (pair) |v| {
        if (v != 0) has_delta = true;
    };
    h.is_lossless = true;
    for (&h.lossless, 0..) |*l, i| {
        l.* = h.segmentQuantizer(i, h.quantizer) == 0 and !has_delta;
        if (!l.*) h.is_lossless = false;
    }
}

fn parseLoopFilter(h: *Header, b: *Bits, s: *const Sequence) Error!void {
    if (h.is_lossless or h.block_copy) return;
    h.levels[0] = @intCast(try b.take(6));
    h.levels[1] = @intCast(try b.take(6));
    if (!s.is_gray and (h.levels[0] != 0 or h.levels[1] != 0)) {
        h.levels[2] = @intCast(try b.take(6));
        h.levels[3] = @intCast(try b.take(6));
    }
    h.sharpness = @intCast(try b.take(3));
    if (!try b.flag()) return;
    h.reference_delta = 1;
    if (!try b.flag()) return;
    for (0..10) |i| if (try b.flag()) {
        const delta = try b.signed(7);
        if (i == 0) h.reference_delta = delta;
    };
}

fn parseCdef(h: *Header, b: *Bits, s: *const Sequence) Error!void {
    if (h.is_lossless or h.block_copy or !s.has_cdef) return;
    h.cdef_damping = @intCast(try b.take(2) + 3);
    h.cdef_bits = @intCast(try b.take(2));
    for (h.cdef_strengths[0 .. @as(usize, 1) << h.cdef_bits]) |*pair| {
        for (pair[0..if (s.is_gray) 1 else 2]) |*strength| {
            const first = try b.take(4);
            const second = try b.take(2);
            strength.* = .{ @intCast(first), @intCast(if (second == 3) 4 else second) };
        }
    }
}

fn parseRestoration(h: *Header, b: *Bits, s: *const Sequence) Error!void {
    if ((h.is_lossless and !h.isUpscaled()) or h.block_copy or !s.has_restoration) return;
    for (h.restoration[0..s.planes()]) |*r| r.* = ([4]Restoration{ .none, .switchable, .wiener, .self_guided })[try b.take(2)];
    const uses_chroma = h.restoration[1] != .none or h.restoration[2] != .none;
    if (h.restoration[0] == .none and !uses_chroma) return;
    var shift: u4 = @intCast(try b.take(1));
    if (s.has_wide_blocks) shift += 1 else if (shift == 1) shift += @intCast(try b.take(1));
    h.restoration_shift = @splat(6 + shift);
    if (s.half_x == 1 and s.half_y == 1 and uses_chroma) h.restoration_shift[1] -= @intCast(try b.take(1));
}

fn parseGrain(h: *Header, b: *Bits, s: *const Sequence) Error!void {
    if (!h.is_showable) return;
    if (!try b.flag()) return;
    var g: Grain = .{ .seed = @intCast(try b.take(16)) };
    try parsePoints(b, &g, 0, 14);
    g.from_luma = !s.is_gray and try b.flag();
    if (!s.is_gray and !g.from_luma and !(s.half_x == 1 and s.half_y == 1 and g.counts[0] == 0)) {
        try parsePoints(b, &g, 1, 10);
        try parsePoints(b, &g, 2, 10);
    }
    g.scaling_shift = @intCast(try b.take(2) + 8);
    g.lag = @intCast(try b.take(2));
    const luma_count = 2 * @as(usize, g.lag) * (@as(usize, g.lag) + 1);
    if (g.counts[0] > 0) try parseCoefficients(b, g.coefficients[0][0..luma_count]);
    for (1..3) |i| if (g.from_luma or g.counts[i] > 0) {
        try parseCoefficients(b, g.coefficients[i][0 .. luma_count + @intFromBool(g.counts[0] > 0)]);
    };
    g.coefficient_shift = @intCast(try b.take(2) + 6);
    g.scale_shift = @intCast(try b.take(2));
    for (0..2) |i| if (g.counts[i + 1] > 0) {
        g.mult[i] = @as(i32, @intCast(try b.take(8))) - 128;
        g.luma_mult[i] = @as(i32, @intCast(try b.take(8))) - 128;
        g.offset[i] = @as(i32, @intCast(try b.take(9))) - 256;
    };
    g.overlaps = try b.flag();
    g.clips = try b.flag();
    h.grain = g;
}

fn parsePoints(b: *Bits, g: *Grain, plane: usize, limit: u32) Error!void {
    const count = try b.take(4);
    if (count > limit) return error.InvalidAv1;
    g.counts[plane] = @intCast(count);
    for (g.points[plane][0..count], 0..) |*point, i| {
        point.* = .{ .value = @intCast(try b.take(8)), .scaling = @intCast(try b.take(8)) };
        if (i > 0 and point.value <= g.points[plane][i - 1].value) return error.InvalidAv1;
    }
}

fn parseCoefficients(b: *Bits, out: []i32) Error!void {
    for (out) |*v| v.* = @as(i32, @intCast(try b.take(8))) - 128;
}
