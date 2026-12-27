const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Frame = @import("Frame.zig");
const Header = @import("Header.zig");
const Picture = @import("Picture.zig");
const Tile = @import("Tile.zig");
const cdef = @import("cdef.zig");
const grain = @import("grain.zig");
const loop_filter = @import("loop_filter.zig");
const restoration = @import("restoration.zig");
const upscale = @import("upscale.zig");

pub const Error = Header.Error || Allocator.Error;

pub const Result = struct {
    sequence: Header.Sequence,
    picture: Picture,

    pub fn deinit(r: *Result, gpa: Allocator) void {
        r.picture.deinit(gpa);
    }
};

const max_pixels = 1 << 27;

const Unit = struct {
    kind: u4,
    layer: ?Header.Layer,
    data: []const u8,

    fn next(rest: *[]const u8) Header.Error!?Unit {
        if (rest.len == 0) return null;
        const first = rest.*[0];
        var at: usize = 1;
        if (first & 0x80 != 0) return error.InvalidAv1;
        var layer: ?Header.Layer = null;
        if (first & 4 != 0) {
            if (rest.len < 2) return error.InvalidAv1;
            layer = .{ .temporal = @intCast(rest.*[1] >> 5), .spatial = @intCast(rest.*[1] >> 3 & 3) };
            at = 2;
        }
        var size = rest.len - at;
        if (first & 2 != 0) size = try readSize(rest.*, &at);
        if (size > rest.len - at) return error.InvalidAv1;
        const unit: Unit = .{ .kind = @intCast(first >> 3 & 15), .layer = layer, .data = rest.*[at..][0..size] };
        rest.* = rest.*[at + size ..];
        return unit;
    }
};

fn readSize(data: []const u8, at: *usize) Header.Error!usize {
    var size: u64 = 0;
    for (0..8) |i| {
        if (at.* >= data.len) return error.InvalidAv1;
        const byte = data[at.*];
        at.* += 1;
        size |= @as(u64, byte & 0x7F) << @intCast(i * 7);
        if (byte & 0x80 == 0) return if (size > std.math.maxInt(u32)) error.InvalidAv1 else @intCast(size);
    }
    return error.InvalidAv1;
}

pub fn decode(gpa: Allocator, io: Io, data: []const u8) Error!Result {
    var rest = data;
    var sequence: ?Header.Sequence = null;
    while (try Unit.next(&rest)) |unit| {
        if (unit.kind == 1) {
            sequence = try .parse(unit.data);
            continue;
        }
        const s = &(sequence orelse continue);
        if (unit.layer) |layer| if (!isWanted(s, layer)) continue;
        if (unit.kind != 3 and unit.kind != 6) continue;
        var bits: Header.Bits = .{ .data = unit.data };
        const header: Header = try .parse(&bits, s, unit.layer orelse .{});
        if (@as(u64, header.upscaled_width) * header.height > max_pixels) return error.UnsupportedAv1;
        if (try hasMoreFrames(s, rest)) return error.UnsupportedAv1;
        const picture = try decodeFrame(gpa, io, s, &header, bits, unit.kind == 6, rest);
        return .{ .sequence = s.*, .picture = picture };
    }
    return error.InvalidAv1;
}

fn hasMoreFrames(s: *const Header.Sequence, following: []const u8) Header.Error!bool {
    var rest = following;
    while (try Unit.next(&rest)) |unit| {
        if (unit.layer) |layer| if (!isWanted(s, layer)) continue;
        if (unit.kind == 3 or unit.kind == 6) return true;
    }
    return false;
}

fn isWanted(s: *const Header.Sequence, layer: Header.Layer) bool {
    const layers = s.operating_points[0].layers;
    return layers == 0 or (layers >> layer.temporal & 1 != 0 and layers >> (@as(u4, layer.spatial) + 8) & 1 != 0);
}

const TileJob = struct {
    gpa: Allocator,
    frame: *Frame,
    failure: std.atomic.Value(u8) = .init(0),

    fn run(j: *TileJob, bounds: Tile.Bounds, data: []const u8) void {
        if (j.failure.load(.monotonic) != 0) return;
        var arena: std.heap.ArenaAllocator = .init(j.gpa);
        defer arena.deinit();
        const tile = Tile.init(arena.allocator(), j.frame, data, bounds) catch return j.failure.store(1, .monotonic);
        tile.decode() catch j.failure.store(2, .monotonic);
    }
};

fn decodeFrame(gpa: Allocator, io: Io, s: *const Header.Sequence, h: *const Header, header_bits: Header.Bits, has_tiles: bool, following: []const u8) Error!Picture {
    const tile_count = h.tile_column_count * h.tile_row_count;
    const tiles = try gpa.alloc([]const u8, tile_count);
    defer gpa.free(tiles);
    try collectTiles(h, tiles, header_bits, has_tiles, following);
    var frame: Frame = try .init(gpa, h, s);
    defer frame.deinit(gpa);
    try decodeTiles(gpa, io, &frame, tiles);
    var picture = try filter(gpa, io, &frame);
    errdefer picture.deinit(gpa);
    if (h.grain) |*g| try grain.apply(gpa, &picture, g, s.matrix == 0);
    return picture;
}

fn collectTiles(h: *const Header, tiles: [][]const u8, header_bits: Header.Bits, has_tiles: bool, following: []const u8) Header.Error!void {
    var done: usize = 0;
    var bits = header_bits;
    if (has_tiles) {
        bits.alignByte();
        try collectGroup(h, tiles, &done, bits);
    }
    var rest = following;
    while (done < tiles.len) {
        const unit = (try Unit.next(&rest)) orelse return error.InvalidAv1;
        switch (unit.kind) {
            4 => try collectGroup(h, tiles, &done, .{ .data = unit.data }),
            1, 2, 3, 6 => return error.InvalidAv1,
            else => {},
        }
    }
}

fn collectGroup(h: *const Header, tiles: [][]const u8, done: *usize, source: Header.Bits) Header.Error!void {
    var bits = source;
    var first: usize = 0;
    var last = tiles.len - 1;
    if (tiles.len > 1 and try bits.flag()) {
        first = try bits.take(h.tile_bits);
        last = try bits.take(h.tile_bits);
    }
    if (first != done.* or last < first or last >= tiles.len) return error.InvalidAv1;
    var data = bits.rest();
    for (tiles[first .. last + 1], first..) |*tile, i| {
        if (i == last) {
            tile.* = data;
            break;
        }
        const n: usize = h.tile_size_bytes;
        if (data.len < n) return error.InvalidAv1;
        var size: usize = 0;
        for (data[0..n], 0..) |byte, k| size |= @as(usize, byte) << @intCast(8 * k);
        if (size >= data.len - n) return error.InvalidAv1;
        tile.* = data[n..][0 .. size + 1];
        data = data[n + size + 1 ..];
    }
    done.* = last + 1;
}

fn decodeTiles(gpa: Allocator, io: Io, frame: *Frame, tiles: []const []const u8) Error!void {
    const h = frame.header;
    var job: TileJob = .{ .gpa = gpa, .frame = frame };
    var group: Io.Group = .init;
    for (tiles, 0..) |data, i| {
        const column = i % h.tile_column_count;
        const row = i / h.tile_column_count;
        const bounds: Tile.Bounds = .{
            .left = h.tile_columns[column],
            .top = h.tile_rows[row],
            .right = h.tile_columns[column + 1],
            .bottom = h.tile_rows[row + 1],
        };
        group.async(io, TileJob.run, .{ &job, bounds, data });
    }
    group.await(io) catch return error.InvalidAv1;
    switch (job.failure.load(.monotonic)) {
        0 => {},
        1 => return error.OutOfMemory,
        else => return error.InvalidAv1,
    }
}

const strip = 32;

const Filters = struct {
    frame: *const Frame,
    cleaned: *const Picture,
    source: *const Picture = undefined,
    target: *const Picture = undefined,
    pictures: restoration.Pictures = undefined,

    fn deblockAcross(j: *const Filters, y: usize) void {
        for (0..j.frame.picture.count) |plane| loop_filter.run(j.frame, .across, @intCast(plane), y, y + strip);
    }

    fn deblockDown(j: *const Filters, y: usize) void {
        for (0..j.frame.picture.count) |plane| loop_filter.run(j.frame, .down, @intCast(plane), y, y + strip);
    }

    fn clean(j: *const Filters, y: usize) void {
        cdef.run(j.frame, j.cleaned, y, y + strip);
    }

    fn widen(j: *const Filters, y: usize) void {
        upscale.run(j.source, j.target, j.frame.columns, y * 4, (y + strip) * 4);
    }

    fn overRows(j: *const Filters, io: Io, comptime step: fn (*const Filters, usize) void) void {
        var group: Io.Group = .init;
        var y: usize = 0;
        while (y < j.frame.rows) : (y += strip) group.async(io, step, .{ j, y });
        group.await(io) catch {};
    }

    fn restore(j: *const Filters, memory: []u16, from: usize, to: usize) void {
        for (from..to) |stripe| restoration.run(j.frame, j.pictures, memory, stripe);
    }
};

fn filter(gpa: Allocator, io: Io, frame: *Frame) Allocator.Error!Picture {
    const h = frame.header;
    var j: Filters = .{ .frame = frame, .cleaned = undefined };
    if (h.levels[0] != 0 or h.levels[1] != 0) {
        j.overRows(io, Filters.deblockAcross);
        j.overRows(io, Filters.deblockDown);
    }
    var deblocked = frame.picture;
    frame.picture.planes = @splat(.{});
    errdefer deblocked.deinit(gpa);
    var restores = false;
    for (h.restoration) |kind| if (kind != .none) {
        restores = true;
    };
    var cleaned: ?Picture = null;
    errdefer if (cleaned) |*c| c.deinit(gpa);
    if (cdef.isUsed(frame)) {
        frame.picture = deblocked;
        defer frame.picture.planes = @splat(.{});
        cleaned = try .like(gpa, &deblocked, deblocked.width);
        cdef.surround(frame);
        j.cleaned = &cleaned.?;
        j.overRows(io, Filters.clean);
        if (!restores) {
            deblocked.deinit(gpa);
            deblocked = cleaned.?;
            cleaned = null;
        }
    }
    if (h.isUpscaled()) {
        try widenPicture(gpa, io, &j, &deblocked);
        if (cleaned) |*c| try widenPicture(gpa, io, &j, c);
    }
    if (!restores) return deblocked;
    const restored: Picture = try restorePicture(gpa, io, &j, &deblocked, if (cleaned) |*c| c else &deblocked);
    deblocked.deinit(gpa);
    if (cleaned) |*c| c.deinit(gpa);
    return restored;
}

fn widenPicture(gpa: Allocator, io: Io, j: *Filters, p: *Picture) Allocator.Error!void {
    const wide: Picture = try .like(gpa, p, j.frame.header.upscaled_width);
    j.source = p;
    j.target = &wide;
    j.overRows(io, Filters.widen);
    p.deinit(gpa);
    p.* = wide;
}

fn restorePicture(gpa: Allocator, io: Io, j: *Filters, deblocked: *const Picture, cleaned: *const Picture) Allocator.Error!Picture {
    var out: Picture = try .like(gpa, cleaned, cleaned.width);
    errdefer out.deinit(gpa);
    j.pictures = .{ .deblocked = deblocked, .cleaned = cleaned, .out = &out };
    const stripes = restoration.stripeCount(out.height);
    const workers = @min(stripes, 16);
    const size = restoration.lineCount(&out);
    const memory = try gpa.alloc(u16, size * workers);
    defer gpa.free(memory);
    var group: Io.Group = .init;
    for (0..workers) |i| {
        group.async(io, Filters.restore, .{ j, memory[i * size ..][0..size], i * stripes / workers, (i + 1) * stripes / workers });
    }
    group.await(io) catch {};
    return out;
}

test "a frame coded at a lower width and scaled up matches libaom" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const data = try Io.Dir.cwd().readFileAlloc(io, "testdata/avif/superres.obu", gpa, .unlimited);
    defer gpa.free(data);
    var result = try decode(gpa, io, data);
    defer result.deinit(gpa);
    var hash: std.hash.Wyhash = .init(0);
    for (result.picture.planes[0..3]) |*plane| for (0..plane.height) |y| hash.update(std.mem.sliceAsBytes(plane.row(y)));
    try std.testing.expectEqual(9579245013414722911, hash.final());
}
