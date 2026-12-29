const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bitmap = @import("png.zig").Bitmap;
const Decoder = @import("../media/av1/Decoder.zig");
const Picture = @import("../media/av1/Picture.zig");
const color = @import("avif_color.zig");

pub const Error = error{ InvalidAvif, UnsupportedAvif } || Allocator.Error;

const max_pixels = 1 << 27;
const max_cells = 4096;

pub fn isAvif(data: []const u8) bool {
    if (data.len < 16 or !std.mem.eql(u8, data[4..8], "ftyp")) return false;
    const size = @min(std.mem.readInt(u32, data[0..4], .big), data.len);
    var at: usize = 8;
    while (at + 4 <= size) : (at += 4) {
        if (at == 12) continue;
        const brand = data[at..][0..4];
        if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis")) return true;
    }
    return false;
}

const Reader = struct {
    data: []const u8,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (r.data.len < n) return error.InvalidAvif;
        defer r.data = r.data[n..];
        return r.data[0..n];
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    fn sized(r: *Reader, bytes: u8) Error!u64 {
        var v: u64 = 0;
        for (try r.take(bytes)) |b| v = v << 8 | b;
        return v;
    }

    fn id(r: *Reader, is_wide: bool) Error!u32 {
        return if (is_wide) try r.int(u32) else try r.int(u16);
    }

    fn version(r: *Reader) Error!struct { u8, u24 } {
        const v = try r.int(u32);
        return .{ @intCast(v >> 24), @truncate(v) };
    }

    fn box(r: *Reader) Error!?Box {
        if (r.data.len < 8) return null;
        const available = r.data;
        var size: u64 = try r.int(u32);
        const kind = (try r.take(4))[0..4].*;
        if (size == 1) size = try r.int(u64);
        const head = available.len - r.data.len;
        if (size == 0) size = available.len;
        if (size < head or size > available.len) return error.InvalidAvif;
        return .{ .kind = kind, .data = try r.take(@intCast(size - head)) };
    }
};

const Box = struct {
    kind: [4]u8,
    data: []const u8,

    fn is(b: Box, name: *const [4]u8) bool {
        return std.mem.eql(u8, &b.kind, name);
    }
};

const Location = struct { method: u8 = 0, base: u64 = 0, count: u16 = 0, extents: []const u8 = &.{} };

const Item = struct {
    kind: [4]u8 = @splat(0),
    location: Location = .{},
    properties: []const u8 = &.{},
};

const Clean = struct { width: [2]u32, height: [2]u32, x: [2]u32, y: [2]u32 };

const Properties = struct {
    width: u32 = 0,
    height: u32 = 0,
    color: ?color.Color = null,
    turns: u2 = 0,
    mirror: ?u1 = null,
    clean: ?Clean = null,
    is_alpha: bool = false,
};

const alpha_names = [_][]const u8{
    "urn:mpeg:mpegB:cicp:systems:auxiliary:alpha",
    "urn:mpeg:hevc:2015:auxid:1",
};

const Decoded = struct {
    picture: Picture,
    color: color.Color,

    fn deinit(d: *Decoded, gpa: Allocator) void {
        d.picture.deinit(gpa);
    }
};

const File = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    data: []const u8,
    primary: ?u32 = null,
    items: std.AutoHashMapUnmanaged(u32, Item) = .empty,
    properties: std.ArrayList(Box) = .empty,
    references: []const u8 = &.{},
    has_wide_references: bool = false,
    has_wide_properties: bool = false,
    embedded: []const u8 = &.{},
    offset_size: u8 = 0,
    length_size: u8 = 0,
    index_size: u8 = 0,

    fn parse(f: *File) Error!void {
        var r: Reader = .{ .data = f.data };
        while (try r.box()) |b| if (b.is("meta")) return f.parseMeta(b.data);
        return error.InvalidAvif;
    }

    fn parseMeta(f: *File, data: []const u8) Error!void {
        var r: Reader = .{ .data = data };
        _ = try r.version();
        while (try r.box()) |b| {
            if (b.is("pitm")) {
                var p: Reader = .{ .data = b.data };
                const version, _ = try p.version();
                f.primary = try p.id(version > 0);
            } else if (b.is("iloc")) {
                try f.parseLocations(b.data);
            } else if (b.is("iinf")) {
                try f.parseItems(b.data);
            } else if (b.is("iprp")) {
                try f.parseProperties(b.data);
            } else if (b.is("iref")) {
                var p: Reader = .{ .data = b.data };
                const version, _ = try p.version();
                f.has_wide_references = version > 0;
                f.references = p.data;
            } else if (b.is("idat")) f.embedded = b.data;
        }
    }

    fn item(f: *File, id: u32) Error!*Item {
        const entry = try f.items.getOrPut(f.arena, id);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    fn parseLocations(f: *File, data: []const u8) Error!void {
        var r: Reader = .{ .data = data };
        const version, _ = try r.version();
        if (version > 2) return error.UnsupportedAvif;
        const sizes = try r.int(u16);
        f.offset_size = @intCast(sizes >> 12);
        f.length_size = @intCast(sizes >> 8 & 15);
        const base_size: u8 = @intCast(sizes >> 4 & 15);
        f.index_size = if (version > 0) @intCast(sizes & 15) else 0;
        for ([_]u8{ f.offset_size, f.length_size, base_size, f.index_size }) |size| if (size != 0 and size != 4 and size != 8) return error.InvalidAvif;
        const count = try r.id(version == 2);
        for (0..count) |_| {
            const id = try r.id(version == 2);
            var l: Location = .{};
            if (version > 0) l.method = @intCast(try r.int(u16) & 15);
            if (try r.int(u16) != 0) return error.UnsupportedAvif;
            l.base = try r.sized(base_size);
            l.count = try r.int(u16);
            l.extents = try r.take(@as(usize, l.count) * (f.offset_size + f.length_size + f.index_size));
            (try f.item(id)).location = l;
        }
    }

    fn parseItems(f: *File, data: []const u8) Error!void {
        var r: Reader = .{ .data = data };
        const version, _ = try r.version();
        _ = try r.id(version > 0);
        while (try r.box()) |b| {
            if (!b.is("infe")) continue;
            var p: Reader = .{ .data = b.data };
            const entry_version, _ = try p.version();
            if (entry_version < 2) continue;
            const id = try p.id(entry_version > 2);
            if (try p.int(u16) != 0) return error.UnsupportedAvif;
            (try f.item(id)).kind = (try p.take(4))[0..4].*;
        }
    }

    fn parseProperties(f: *File, data: []const u8) Error!void {
        var r: Reader = .{ .data = data };
        while (try r.box()) |b| {
            if (b.is("ipco")) {
                var p: Reader = .{ .data = b.data };
                while (try p.box()) |property| try f.properties.append(f.arena, property);
            } else if (b.is("ipma")) {
                try f.parseAssociations(b.data);
            }
        }
    }

    fn parseAssociations(f: *File, data: []const u8) Error!void {
        var r: Reader = .{ .data = data };
        const version, const flags = try r.version();
        f.has_wide_properties = flags & 1 != 0;
        const count = try r.int(u32);
        for (0..count) |_| {
            const id = try r.id(version > 0);
            const n = try r.int(u8);
            (try f.item(id)).properties = try r.take(@as(usize, n) * @as(usize, if (f.has_wide_properties) 2 else 1));
        }
    }

    fn propertiesOf(f: *const File, it: *const Item) Error!Properties {
        var out: Properties = .{};
        var r: Reader = .{ .data = it.properties };
        while (r.data.len > 0) {
            const raw = if (f.has_wide_properties) try r.int(u16) else try r.int(u8);
            const top = @as(u16, if (f.has_wide_properties) 0x8000 else 0x80);
            const index = raw & ~top;
            if (index == 0) continue;
            if (index > f.properties.items.len) return error.InvalidAvif;
            try readProperty(&out, f.properties.items[index - 1], raw & top != 0);
        }
        return out;
    }

    fn contents(f: *const File, it: *const Item) Error![]const u8 {
        const source = switch (it.location.method) {
            0 => f.data,
            1 => f.embedded,
            else => return error.UnsupportedAvif,
        };
        var r: Reader = .{ .data = it.location.extents };
        if (it.location.count == 1) return f.extent(&r, it.location.base, source);
        var joined: std.ArrayList(u8) = .empty;
        for (0..it.location.count) |_| {
            const part = try f.extent(&r, it.location.base, source);
            if (joined.items.len + part.len > f.data.len) return error.InvalidAvif;
            try joined.appendSlice(f.arena, part);
        }
        return joined.items;
    }

    fn extent(f: *const File, r: *Reader, base: u64, source: []const u8) Error![]const u8 {
        _ = try r.sized(f.index_size);
        const start = base +| try r.sized(f.offset_size);
        if (start > source.len) return error.InvalidAvif;
        const rest = source[@intCast(start)..];
        const length = try r.sized(f.length_size);
        if (length == 0) return rest;
        if (length > rest.len) return error.InvalidAvif;
        return rest[0..@intCast(length)];
    }

    const Reference = struct { kind: [4]u8, from: u32, to: []const u8 };

    fn nextReference(f: *const File, r: *Reader) Error!?Reference {
        const b = (try r.box()) orelse return null;
        var p: Reader = .{ .data = b.data };
        const from = try p.id(f.has_wide_references);
        const count = try p.int(u16);
        return .{ .kind = b.kind, .from = from, .to = try p.take(@as(usize, count) * @as(usize, if (f.has_wide_references) 4 else 2)) };
    }

    fn cellsOf(f: *const File, id: u32) Error![]const u8 {
        var r: Reader = .{ .data = f.references };
        while (try f.nextReference(&r)) |ref| {
            if (ref.from == id and std.mem.eql(u8, &ref.kind, "dimg")) return ref.to;
        }
        return error.InvalidAvif;
    }

    fn refersTo(f: *const File, from: u32, kind: *const [4]u8, id: u32) Error!bool {
        var r: Reader = .{ .data = f.references };
        while (try f.nextReference(&r)) |ref| {
            if (ref.from != from or !std.mem.eql(u8, &ref.kind, kind)) continue;
            var ids: Reader = .{ .data = ref.to };
            while (ids.data.len > 0) if (try ids.id(f.has_wide_references) == id) return true;
        }
        return false;
    }

    fn alphaOf(f: *const File, id: u32) Error!?u32 {
        var r: Reader = .{ .data = f.references };
        while (try f.nextReference(&r)) |ref| {
            if (!std.mem.eql(u8, &ref.kind, "auxl")) continue;
            var ids: Reader = .{ .data = ref.to };
            while (ids.data.len > 0) {
                if (try ids.id(f.has_wide_references) != id) continue;
                const it = f.items.getPtr(ref.from) orelse continue;
                if ((try f.propertiesOf(it)).is_alpha) return ref.from;
            }
        }
        return null;
    }

    fn decodeItem(f: *const File, id: u32) Error!Decoded {
        const it = f.items.getPtr(id) orelse return error.InvalidAvif;
        if (std.mem.eql(u8, &it.kind, "grid")) return f.decodeGrid(id, it);
        return f.decodeCoded(it);
    }

    fn decodeCoded(f: *const File, it: *const Item) Error!Decoded {
        if (!std.mem.eql(u8, &it.kind, "av01")) return error.UnsupportedAvif;
        const properties = try f.propertiesOf(it);
        var result = Decoder.decode(f.gpa, f.io, try f.contents(it)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAv1 => return error.InvalidAvif,
            error.UnsupportedAv1 => return error.UnsupportedAvif,
        };
        errdefer result.deinit(f.gpa);
        const p = &result.picture;
        if (properties.width != p.width or properties.height != p.height) return error.InvalidAvif;
        const s = &result.sequence;
        return .{ .picture = p.*, .color = properties.color orelse .{ .primaries = s.primaries, .matrix = s.matrix, .is_full = s.full_range } };
    }

    const CellJob = struct {
        file: *const File,
        id: u32,
        result: Error!Decoded = error.InvalidAvif,

        fn run(j: *CellJob) void {
            const it = j.file.items.getPtr(j.id) orelse return;
            j.result = j.file.decodeCoded(it);
        }
    };

    fn decodeGrid(f: *const File, id: u32, it: *const Item) Error!Decoded {
        var r: Reader = .{ .data = try f.contents(it) };
        if (try r.int(u8) != 0) return error.UnsupportedAvif;
        const is_wide = try r.int(u8) & 1 != 0;
        const rows = @as(usize, try r.int(u8)) + 1;
        const columns = @as(usize, try r.int(u8)) + 1;
        const width = try r.id(is_wide);
        const height = try r.id(is_wide);
        if (width == 0 or height == 0 or @as(u64, width) * height > max_pixels or rows * columns > max_cells) return error.UnsupportedAvif;
        var ids: Reader = .{ .data = try f.cellsOf(id) };
        const jobs = try f.gpa.alloc(CellJob, rows * columns);
        defer f.gpa.free(jobs);
        for (jobs) |*job| job.* = .{ .file = f, .id = try ids.id(f.has_wide_references) };
        defer for (jobs) |*job| if (job.result) |*d| d.deinit(f.gpa) else |_| {};
        var whole = try f.joinCells(jobs, columns, width, height);
        if ((try f.propertiesOf(it)).color) |c| whole.color = c;
        return whole;
    }

    fn joinCells(f: *const File, jobs: []CellJob, columns: usize, width: u32, height: u32) Error!Decoded {
        jobs[0].run();
        const first = try jobs[0].result;
        const cell = first.picture;
        const rows = jobs.len / columns;
        if (@as(u64, cell.width) * columns < width or @as(u64, cell.height) * rows < height) return error.InvalidAvif;
        if (@as(u64, cell.width) * (columns - 1) >= width or @as(u64, cell.height) * (rows - 1) >= height) return error.InvalidAvif;
        if (cell.width & cell.half_x != 0 or cell.height & cell.half_y != 0) return error.InvalidAvif;
        var whole: Picture = try .init(f.gpa, width, height, cell.depth, cell.half_x, cell.half_y, cell.count);
        errdefer whole.deinit(f.gpa);
        var group: Io.Group = .init;
        for (jobs[1..]) |*job| group.async(f.io, CellJob.run, .{job});
        group.await(f.io) catch return error.InvalidAvif;
        for (jobs, 0..) |*job, i| {
            const d = try job.result;
            const p = &d.picture;
            const is_alike = p.width == cell.width and p.height == cell.height and p.depth == cell.depth and p.count == cell.count and
                p.half_x == cell.half_x and p.half_y == cell.half_y and std.meta.eql(d.color, first.color);
            if (!is_alike) return error.InvalidAvif;
            place(&whole, p, i % columns, i / columns);
        }
        return .{ .picture = whole, .color = first.color };
    }
};

fn place(whole: *const Picture, cell: *const Picture, column: usize, row: usize) void {
    for (whole.planes[0..whole.count], cell.planes[0..cell.count]) |*to, *from| {
        const left = column * from.width;
        const top = row * from.height;
        const width = @min(from.width, to.width - left);
        for (0..@min(from.height, to.height - top)) |y| @memcpy(to.row(top + y)[left..][0..width], from.row(y)[0..width]);
    }
}

fn readProperty(out: *Properties, b: Box, is_essential: bool) Error!void {
    var r: Reader = .{ .data = b.data };
    if (b.is("ispe")) {
        _ = try r.version();
        out.width = try r.int(u32);
        out.height = try r.int(u32);
    } else if (b.is("colr")) {
        if (!std.mem.eql(u8, try r.take(4), "nclx")) return;
        out.color = .{ .primaries = try r.int(u16), .matrix = undefined };
        _ = try r.int(u16);
        out.color.?.matrix = try r.int(u16);
        out.color.?.is_full = try r.int(u8) >> 7 != 0;
    } else if (b.is("irot")) {
        out.turns = @truncate(try r.int(u8));
    } else if (b.is("imir")) {
        out.mirror = @truncate(try r.int(u8));
    } else if (b.is("clap")) {
        out.clean = .{ .width = try pair(&r), .height = try pair(&r), .x = try pair(&r), .y = try pair(&r) };
    } else if (b.is("auxC")) {
        _ = try r.version();
        const name = std.mem.sliceTo(r.data, 0);
        for (alpha_names) |known| if (std.mem.eql(u8, name, known)) {
            out.is_alpha = true;
        };
    } else if (is_essential) {
        for ([_]*const [4]u8{ "av1C", "pixi", "a1op", "lsel", "pasp", "a1lx", "clli", "mdcv" }) |known| if (b.is(known)) return;
        return error.UnsupportedAvif;
    }
}

fn pair(r: *Reader) Error![2]u32 {
    return .{ try r.int(u32), try r.int(u32) };
}

pub fn decode(gpa: Allocator, arena: Allocator, io: Io, data: []const u8) Error!Bitmap {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var f: File = .{ .gpa = gpa, .arena = scratch.allocator(), .io = io, .data = data };
    try f.parse();
    const id = f.primary orelse return error.InvalidAvif;
    const it = f.items.getPtr(id) orelse return error.InvalidAvif;
    const properties = try f.propertiesOf(it);
    var main = try f.decodeItem(id);
    defer main.deinit(gpa);
    const p = &main.picture;
    const alpha_id = try f.alphaOf(id);
    var alpha: ?Decoded = if (alpha_id) |a| try f.decodeItem(a) else null;
    defer if (alpha) |*a| a.deinit(gpa);
    var mask: ?color.Alpha = null;
    if (alpha) |*a| {
        if (a.picture.width != p.width or a.picture.height != p.height) return error.UnsupportedAvif;
        mask = .{ .picture = &a.picture, .is_full = a.color.is_full, .is_premultiplied = try f.refersTo(id, "prem", alpha_id.?) };
    }
    const area = cropOf(properties.clean, p.width, p.height);
    const is_plain = area.width == p.width and area.height == p.height and properties.turns == 0 and properties.mirror == null;
    const pixels = try (if (is_plain) arena else gpa).alloc(u32, @as(usize, p.width) * p.height);
    defer if (!is_plain) gpa.free(pixels);
    color.convert(io, p, main.color, mask, pixels) catch return error.UnsupportedAvif;
    if (is_plain) return .{ .width = p.width, .height = p.height, .pixels = pixels };
    return orient(arena, pixels, p.width, area, properties);
}

const Area = struct { width: u32, height: u32 };

fn cropOf(clean: ?Clean, width: u32, height: u32) Area {
    const whole: Area = .{ .width = width, .height = height };
    const c = clean orelse return whole;
    return .{
        .width = cropAxis(c.width, c.x, width) orelse return whole,
        .height = cropAxis(c.height, c.y, height) orelse return whole,
    };
}

fn cropAxis(size: [2]u32, offset: [2]u32, full: u32) ?u32 {
    if (size[1] == 0 or offset[1] == 0 or offset[1] > std.math.maxInt(i32)) return null;
    const length = size[0] / size[1];
    if (size[0] % size[1] != 0 or length == 0 or length > full) return null;
    const shift = @as(i128, @as(i32, @bitCast(offset[0]))) * 2 + @as(i128, full - length) * offset[1];
    return if (shift == 0) length else null;
}

fn orient(arena: Allocator, pixels: []const u32, stride: u32, a: Area, p: Properties) Error!Bitmap {
    const is_sideways = p.turns & 1 == 1;
    const width = if (is_sideways) a.height else a.width;
    const height = if (is_sideways) a.width else a.height;
    const out = try arena.alloc(u32, @as(usize, width) * height);
    for (0..height) |row| for (out[row * width ..][0..width], 0..) |*o, column| {
        const x = if (p.mirror == 1) width - 1 - column else column;
        const y = if (p.mirror == 0) height - 1 - row else row;
        const from_x, const from_y = switch (p.turns) {
            0 => .{ x, y },
            1 => .{ a.width - 1 - y, x },
            2 => .{ a.width - 1 - x, a.height - 1 - y },
            3 => .{ y, a.height - 1 - x },
        };
        o.* = pixels[from_y * stride + from_x];
    };
    return .{ .width = width, .height = height, .pixels = out };
}

fn readSample(name: []const u8) ![]u8 {
    const path = try std.mem.concat(std.testing.allocator, u8, &.{ "testdata/avif/", name });
    defer std.testing.allocator.free(path);
    return Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
}

test "AVIF images decode to the pixels Chromium shows" {
    const gpa = std.testing.allocator;
    const Sample = struct { name: []const u8, width: u32, height: u32, hash: u64 };
    const samples = [_]Sample{
        .{ .name = "photo.avif", .width = 157, .height = 101, .hash = 15189914431505284608 },
        .{ .name = "gray.avif", .width = 157, .height = 101, .hash = 17313266329439503691 },
        .{ .name = "grain.avif", .width = 157, .height = 101, .hash = 5439152554464959140 },
        .{ .name = "screen.avif", .width = 150, .height = 200, .hash = 4789910712519612487 },
        .{ .name = "alpha.avif", .width = 200, .height = 150, .hash = 3522550748859666847 },
    };
    for (samples) |sample| {
        const data = try readSample(sample.name);
        defer gpa.free(data);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try std.testing.expect(isAvif(data));
        const bitmap = try decode(gpa, arena.allocator(), std.testing.io, data);
        try std.testing.expectEqual(sample.width, bitmap.width);
        try std.testing.expectEqual(sample.height, bitmap.height);
        try std.testing.expectEqual(sample.hash, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(bitmap.pixels)));
    }
}

test "damaged AVIF images fail cleanly" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for ([_][]const u8{ "photo.avif", "screen.avif", "alpha.avif" }) |name| {
        const data = try readSample(name);
        defer gpa.free(data);
        for (0..60) |_| {
            const copy = try gpa.dupe(u8, data);
            defer gpa.free(copy);
            for (0..3) |_| copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = decode(gpa, arena.allocator(), std.testing.io, copy[0 .. copy.len - random.uintLessThan(usize, 200)]) catch continue;
        }
    }
}
