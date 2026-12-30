const std = @import("std");
const platform = @import("../platform.zig");
const Path = @import("../Path.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const TrueType = @import("TrueType.zig");
const Rasterizer = @import("../Rasterizer.zig");
const AutoHinter = @import("AutoHinter.zig");
const contrast = @import("contrast.zig");
const WebFonts = @import("WebFonts.zig");
pub const Text = @import("Text.zig");
const Shaper = @import("shape/Shaper.zig");
const png = @import("../image/png.zig");
const Stroker = @import("../Stroker.zig");

const Library = @This();

gpa: Allocator,
io: Io,
arena: std.heap.ArenaAllocator,
faces: std.ArrayList(*Face) = .empty,
selections: std.HashMapUnmanaged(Request, *Face, RequestContext, 80) = .empty,
fallbacks: std.AutoHashMapUnmanaged(u21, *Face) = .empty,
masks: std.AutoHashMapUnmanaged(MaskKey, Rasterizer.Mask) = .empty,
pictures: std.AutoHashMapUnmanaged(PictureKey, ?Picture) = .empty,
contrast_tables: contrast.Tables,
adopted: std.AutoHashMapUnmanaged([32]u8, Adopted) = .empty,
adopted_faces: std.AutoHashMapUnmanaged(AdoptedKey, *Face) = .empty,
synthesized: std.AutoHashMapUnmanaged(SynthesisKey, *Face) = .empty,
text: Text,
selection_count: u64 = 0,

pub const Adopted = struct { data: []const u8, varies: bool, id: u32 };
const AdoptedKey = struct { id: u32, weight: u16 };
const SynthesisKey = struct { face: u32, added: Synthesis };
pub const Synthesis = packed struct(u8) { weight: bool = false, style: bool = false, _: u6 = 0 };

pub const Face = struct {
    path: []const u8,
    member: u32,
    family: []const u8,
    group: []const u8 = "",
    is_narrow: bool = false,
    weight: u16,
    italic: bool,
    index: u32,
    state: union(enum) { unloaded, failed, loaded: TrueType } = .unloaded,
    hinter: ?AutoHinter = null,
    latin: ?*Text.Latin = null,
    shaper: ?*Shaper = null,
    added: Synthesis = .{},

    pub fn font(f: *const Face) *const TrueType {
        return &f.state.loaded;
    }

    pub fn scale(f: *const Face, size: f32) f32 {
        return size / f.font().units_per_em;
    }

    pub fn advanceScale(f: *const Face, size: f32) f32 {
        return @round(@trunc(size * 64) * 65536 / f.font().units_per_em) / (64 * 65536);
    }
};

pub const Request = struct {
    families: []const u8,
    weight: u16,
    italic: bool,
    allowed: Synthesis = .{ .weight = true, .style = true },
};

pub const RequestContext = struct {
    pub fn hash(_: RequestContext, r: Request) u64 {
        return std.hash.Wyhash.hash(@as(u64, @as(u8, @bitCast(r.allowed))) << 32 | @as(u64, r.weight) << 1 | @intFromBool(r.italic), r.families);
    }
    pub fn eql(_: RequestContext, a: Request, b: Request) bool {
        return a.weight == b.weight and a.italic == b.italic and a.allowed == b.allowed and std.mem.eql(u8, a.families, b.families);
    }
};

const PictureKey = struct { face: u32, glyph: u16 };

pub const Picture = struct {
    levels: []const png.Bitmap,
    ppem: f32,
    left: f32,
    top: f32,
};

const MaskKey = struct { face: u32, size_bits: u32, glyph: u16, subpixel: u8 };

pub const subpixel_steps = 4;

pub fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) !*Library {
    const lib = try gpa.create(Library);
    lib.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .contrast_tables = contrast.compute(), .text = .init(gpa) };
    errdefer lib.deinit();
    try lib.scan(environ);
    if (lib.faces.items.len == 0) return error.NoFontsFound;
    return lib;
}

pub fn deinit(lib: *Library) void {
    const gpa = lib.gpa;
    lib.faces.deinit(gpa);
    lib.selections.deinit(gpa);
    lib.fallbacks.deinit(gpa);
    lib.masks.deinit(gpa);
    lib.pictures.deinit(gpa);
    lib.adopted.deinit(gpa);
    lib.adopted_faces.deinit(gpa);
    lib.synthesized.deinit(gpa);
    lib.text.deinit();
    lib.arena.deinit();
    gpa.destroy(lib);
}

fn scan(lib: *Library, environ: *const std.process.Environ.Map) !void {
    var scratch: std.heap.ArenaAllocator = .init(lib.gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (platform.is_windows) {
        for ([_][2][]const u8{ .{ "SystemRoot", "Fonts" }, .{ "LOCALAPPDATA", "Microsoft\\Windows\\Fonts" } }) |d| {
            if (environ.get(d[0])) |base| try dirs.put(tmp, try std.fs.path.join(tmp, &.{ base, d[1] }), {});
        }
    }
    try lib.readFontconfig(tmp, "/etc/fonts/fonts.conf", &dirs);
    if (Io.Dir.openDirAbsolute(lib.io, "/etc/fonts/conf.d", .{ .iterate = true })) |dir| {
        defer dir.close(lib.io);
        var it = dir.iterate();
        while (it.next(lib.io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
            try lib.readFontconfig(tmp, try std.fmt.allocPrint(tmp, "/etc/fonts/conf.d/{s}", .{entry.name}), &dirs);
        }
    } else |_| {}
    for ([_][]const u8{ "/usr/share/fonts", "/usr/local/share/fonts", "/System/Library/Fonts", "/Library/Fonts" }) |d| try dirs.put(tmp, d, {});
    if (environ.get("HOME")) |home| {
        for ([_][]const u8{ ".fonts", ".local/share/fonts", "Library/Fonts" }) |d| {
            try dirs.put(tmp, try std.fmt.allocPrint(tmp, "{s}/{s}", .{ home, d }), {});
        }
    }
    for (dirs.keys()) |d| lib.scanDir(tmp, d) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => continue,
    };
}

fn readFontconfig(lib: *Library, tmp: Allocator, path: []const u8, dirs: *std.StringArrayHashMapUnmanaged(void)) Allocator.Error!void {
    const text = Io.Dir.cwd().readFileAlloc(lib.io, path, tmp, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return,
    };
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, "<dir>")) |at| {
        const start = at + "<dir>".len;
        const end = std.mem.findPos(u8, text, start, "</dir>") orelse return;
        const dir = std.mem.trim(u8, text[start..end], " \t\r\n");
        if (std.mem.startsWith(u8, dir, "/")) try dirs.put(tmp, dir, {});
        pos = end;
    }
}

fn scanDir(lib: *Library, tmp: Allocator, path: []const u8) !void {
    const dir = try Io.Dir.openDirAbsolute(lib.io, path, .{ .iterate = true });
    defer dir.close(lib.io);
    var walker = try dir.walk(tmp);
    defer walker.deinit();
    while (try walker.next(lib.io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const extension = std.fs.path.extension(entry.basename);
        const collection = std.ascii.eqlIgnoreCase(extension, ".ttc");
        if (!collection and !std.ascii.eqlIgnoreCase(extension, ".ttf") and !std.ascii.eqlIgnoreCase(extension, ".otf")) continue;
        const full = try std.fmt.allocPrint(lib.arena.allocator(), "{s}/{s}", .{ path, entry.path });
        for (0..if (collection) 16 else 1) |member| lib.addFace(full, @intCast(member)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => break,
        };
    }
}

fn addFace(lib: *Library, path: []const u8, member: u32) !void {
    const file = try Io.Dir.openFileAbsolute(lib.io, path, .{});
    defer file.close(lib.io);
    var header: [12 + 64 * 16]u8 = undefined;
    var directory: TrueType.Table = .{ .bytes = header[0..try file.readPositionalAll(lib.io, &header, 0)] };
    if (directory.u32At(0) == 0x74746366) {
        if (member >= directory.u32At(8)) return error.NoSuchMember;
        const start = TrueType.directoryOffset(directory, member);
        directory.bytes = header[0..try file.readPositionalAll(lib.io, &header, start)];
    }

    var name_buf: [32 * 1024]u8 = undefined;
    var os2_buf: [64]u8 = undefined;
    var name: TrueType.Table = .{};
    var os2: TrueType.Table = .{};
    var has_outlines = false;
    var varies = false;
    for (0..@min(directory.u16At(4), 64)) |i| {
        const record = directory.from(12 + i * 16);
        if (record.bytes.len < 16) break;
        const tag = record.bytes[0..4];
        for ([_][]const u8{ "glyf", "CFF2", "CFF ", "CBDT" }) |t| if (std.mem.eql(u8, tag, t)) {
            has_outlines = true;
            if (t[3] == '2') varies = true;
        };
        const target, const buf: []u8 = if (std.mem.eql(u8, tag, "name"))
            .{ &name, &name_buf }
        else if (std.mem.eql(u8, tag, "OS/2"))
            .{ &os2, &os2_buf }
        else
            continue;
        const want = buf[0..@min(buf.len, record.u32At(12))];
        target.bytes = want[0..try file.readPositionalAll(lib.io, want, record.u32At(8))];
    }
    if (!has_outlines) return;
    const arena = lib.arena.allocator();
    const family = (try familyName(arena, name, 1)) orelse return;
    const group = (try familyName(arena, name, 16)) orelse "";
    const width = os2.u16At(6);
    const own_weight: u16 = if (os2.u16At(4) == 0) 400 else os2.u16At(4);
    const weights: []const u16 = if (varies) &.{ 400, 700 } else &.{own_weight};
    for (weights) |weight| {
        const face = try arena.create(Face);
        face.* = .{
            .path = path,
            .member = member,
            .family = family,
            .group = group,
            .is_narrow = width != 5 and width != 0,
            .weight = weight,
            .italic = os2.u16At(62) & 1 != 0,
            .index = @intCast(lib.faces.items.len),
        };
        try lib.faces.append(lib.gpa, face);
    }
}

fn familyName(arena: Allocator, name: TrueType.Table, which: u16) Allocator.Error!?[]const u8 {
    const windows = 3;
    const macintosh = 1;
    const strings = name.from(name.u16At(4));
    // Some fonts of macOS only have names for the Macintosh, which take one byte per letter.
    for ([_]u16{ windows, macintosh }) |system| for (0..name.u16At(2)) |i| {
        const record = name.from(6 + i * 12);
        if (record.u16At(0) != system or record.u16At(6) != which) continue;
        if (system == macintosh and (record.u16At(2) != 0 or record.u16At(4) != 0)) continue;
        const text = strings.from(record.u16At(10));
        const size: usize = if (system == windows) 2 else 1;
        const len = @min(record.u16At(8), text.bytes.len) / size;
        const out = try arena.alloc(u8, len);
        for (out, 0..) |*c, j| {
            const unit = if (system == windows) text.u16At(j * 2) else text.bytes[j];
            c.* = if (unit < 0x80) std.ascii.toLower(@intCast(unit)) else '?';
        }
        return out;
    };
    return null;
}

const serif_fonts = [_][]const u8{ "liberation serif", "times new roman", "tinos", "noto serif", "dejavu serif", "freeserif" };
const sans_fonts = [_][]const u8{ "dejavu sans", "noto sans", "liberation sans", "arial", "arimo", "freesans" };
const mono_fonts = [_][]const u8{ "dejavu sans mono", "noto sans mono", "liberation mono", "courier new", "cousine", "freemono" };
const arial_fonts = [_][]const u8{ "liberation sans", "arial", "arimo" } ++ sans_fonts;
const courier_fonts = [_][]const u8{ "liberation mono", "courier new", "cousine" } ++ mono_fonts;

const aliases: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "serif", &serif_fonts },
    .{ "times", &serif_fonts },
    .{ "times new roman", &serif_fonts },
    .{ "sans-serif", &arial_fonts },
    .{ "system-ui", &sans_fonts },
    .{ "arial", &arial_fonts },
    .{ "helvetica", &arial_fonts },
    .{ "monospace", &mono_fonts },
    .{ "courier", &courier_fonts },
    .{ "courier new", &courier_fonts },
});

pub fn select(lib: *Library, request: Request) Allocator.Error!*Face {
    if (lib.selections.get(request)) |face| return face;
    const face = try lib.selectUncached(request);
    var key = request;
    key.families = try lib.arena.allocator().dupe(u8, request.families);
    try lib.selections.put(lib.gpa, key, face);
    return face;
}

fn selectUncached(lib: *Library, request: Request) Allocator.Error!*Face {
    var it = std.mem.splitScalar(u8, request.families, ',');
    while (it.next()) |raw| {
        var buf: [64]u8 = undefined;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n\"'");
        if (trimmed.len == 0 or trimmed.len > buf.len) continue;
        const family = std.ascii.lowerString(&buf, trimmed);
        if (try lib.matchFamily(family, request)) |f| return f;
    }
    for (serif_fonts ++ sans_fonts) |name| if (try lib.match(name, request)) |f| return lib.adapt(f, request);
    for (lib.faces.items) |f| if (try lib.load(f)) return lib.adapt(f, request);
    @panic("none of the installed fonts could be read");
}

pub fn matchFamily(lib: *Library, family: []const u8, request: Request) Allocator.Error!?*Face {
    if (try lib.match(family, request)) |f| return try lib.adapt(f, request);
    for (aliases.get(family) orelse return null) |name| if (try lib.match(name, request)) |f| return try lib.adapt(f, request);
    return null;
}

fn adapt(lib: *Library, face: *Face, request: Request) Allocator.Error!*Face {
    return lib.synthesize(face, .{
        .weight = request.allowed.weight and request.weight > face.weight + 200,
        .style = request.allowed.style and request.italic and !face.italic,
    });
}

pub fn synthesize(lib: *Library, face: *Face, added: Synthesis) Allocator.Error!*Face {
    if (added == Synthesis{} or face.font().bitmaps != null) return face;
    const entry = try lib.synthesized.getOrPut(lib.gpa, .{ .face = face.index, .added = added });
    if (!entry.found_existing) {
        errdefer lib.synthesized.removeByPtr(entry.key_ptr);
        const made = try lib.arena.allocator().create(Face);
        made.* = face.*;
        made.index = (2 << 24) + lib.synthesized.count();
        made.added = added;
        made.hinter = null;
        made.latin = null;
        entry.value_ptr.* = made;
    }
    return entry.value_ptr.*;
}

fn addSynthesis(face: *const Face, path: *Path, size: f32) Allocator.Error!void {
    if (face.added.style) for (path.points.items) |*p| {
        p[0] -= p[1] / 4;
    };
    if (!face.added.weight or path.verbs.items.len == 0) return;
    const share = std.math.clamp((size - 9) / 27, 0, 1);
    if (path.signedArea() < 0) try path.reverse();
    var outer: Path = .{ .gpa = path.gpa };
    defer outer.deinit();
    try Stroker.stroke(&outer, path, size * std.math.lerp(1.0 / 24.0, 1.0 / 32.0, share));
    try path.addPath(&outer);
}

pub fn adopt(lib: *Library, data: []const u8) Allocator.Error!?Adopted {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &hash, .{});
    if (lib.adopted.get(hash)) |a| return a;
    const font = TrueType.init(data, .{ .member = 0, .weight = 400 }) catch return null;
    const file: TrueType.Tables = .{ .file = .{ .bytes = data }, .directory = font.directory };
    const a: Adopted = .{ .data = try lib.arena.allocator().dupe(u8, data), .varies = file.find("fvar") != null, .id = lib.adopted.count() };
    try lib.adopted.put(lib.gpa, hash, a);
    return a;
}

pub fn adoptedFace(lib: *Library, a: Adopted, weight: u16) Allocator.Error!?*Face {
    const key: AdoptedKey = .{ .id = a.id, .weight = if (a.varies) weight else 0 };
    if (lib.adopted_faces.get(key)) |f| return f;
    const arena = lib.arena.allocator();
    var font = TrueType.init(a.data, .{ .member = 0, .weight = @floatFromInt(weight) }) catch return null;
    try font.prepareAdvances(arena);
    const face = try arena.create(Face);
    face.* = .{ .path = "", .member = 0, .family = "", .weight = weight, .italic = false, .index = (1 << 24) + lib.adopted_faces.count(), .state = .{ .loaded = font } };
    try lib.adopted_faces.put(lib.gpa, key, face);
    return face;
}

fn match(lib: *Library, family: []const u8, request: Request) Allocator.Error!?*Face {
    var best: ?*Face = null;
    var best_score: u32 = std.math.maxInt(u32);
    for (lib.faces.items) |f| {
        const is_own = std.mem.eql(u8, f.family, family);
        if (!is_own and !std.mem.eql(u8, f.group, family)) continue;
        const difference = @abs(darkness(f.weight) - darkness(request.weight));
        const score: u32 = difference + @as(u32, if (f.italic != request.italic) 2000 else 0) + @as(u32, if (!is_own and f.is_narrow) 5000 else 0);
        if (score < best_score and try lib.load(f)) {
            best = f;
            best_score = score;
        }
    }
    return best;
}

fn darkness(weight: u16) i32 {
    const steps = [_][2]i32{ .{ 0, 0 }, .{ 100, 0 }, .{ 200, 40 }, .{ 300, 50 }, .{ 350, 55 }, .{ 380, 75 }, .{ 400, 80 }, .{ 500, 100 }, .{ 600, 180 }, .{ 700, 200 }, .{ 800, 205 }, .{ 900, 210 }, .{ 1000, 215 } };
    for (steps[0 .. steps.len - 1], steps[1..]) |a, b| {
        if (weight <= b[0]) return a[1] + @divTrunc((weight - a[0]) * (b[1] - a[1]), b[0] - a[0]);
    }
    return 215;
}

fn load(lib: *Library, face: *Face) Allocator.Error!bool {
    if (face.state == .unloaded) {
        face.state = .failed;
        const data = Io.Dir.cwd().readFileAlloc(lib.io, face.path, lib.arena.allocator(), .limited(64 << 20)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return false,
        };
        face.state = .{ .loaded = TrueType.init(data, .{ .member = face.member, .weight = @floatFromInt(face.weight) }) catch return false };
    }
    return face.state == .loaded;
}

pub fn faceFor(lib: *Library, primary: *Face, cp: u21, as_emoji: bool) Allocator.Error!*Face {
    if (as_emoji) for ([_][]const u8{ "noto color emoji", "twemoji" }) |name| {
        const f = (try lib.match(name, .{ .families = "", .weight = 400, .italic = false })) orelse continue;
        if (f.font().bitmaps != null and f.font().glyphIndex(cp) != 0) return f;
    };
    if (primary.font().glyphIndex(cp) != 0) return primary;
    return lib.synthesize(try lib.fallbackFor(primary, cp), .{
        .weight = primary.added.weight or primary.weight >= 600,
        .style = primary.added.style or primary.italic,
    });
}

fn fallbackFor(lib: *Library, primary: *Face, cp: u21) Allocator.Error!*Face {
    const entry = try lib.fallbacks.getOrPut(lib.gpa, cp);
    if (!entry.found_existing) {
        entry.value_ptr.* = primary;
        for ([_][]const u8{ "dejavu sans", "freeserif", "freesans", "freemono", "noto sans", "noto sans cjk kr", "unifont", "arial unicode ms" }) |name| {
            const f = (try lib.match(name, .{ .families = "", .weight = 400, .italic = false })) orelse continue;
            if (f.font().glyphIndex(cp) != 0) {
                entry.value_ptr.* = f;
                break;
            }
        }
    }
    return entry.value_ptr.*;
}

pub const TextStyle = struct {
    face: *Face,
    size: f32,
    letter_spacing: f32 = 0,
    web: ?*const WebFonts.Selection = null,
    features: *const Text.Features = &Text.Features.default,
    is_rtl: bool = false,
    around: [2]u21 = .{ 0, 0 },
};

pub const Glyph = struct {
    face: *Face,
    index: u16,
    x: f32,
    y: f32 = 0,
    cluster: u32 = 0,
};

pub const GlyphIterator = Text.GlyphIterator;

pub inline fn decode(text: []const u8, pos: *usize) u21 {
    const first = text[pos.*];
    if (first < 0x80) {
        pos.* += 1;
        return first;
    }
    return decodeSlow(text, pos);
}

fn decodeSlow(text: []const u8, pos: *usize) u21 {
    const rest = text[pos.*..];
    const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
    if (len != 0 and len <= rest.len) {
        if (std.unicode.utf8Decode(rest[0..len])) |cp| {
            pos.* += len;
            return cp;
        } else |_| {}
    }
    pos.* += 1;
    return 0xFFFD;
}

pub fn textWidth(lib: *Library, style: TextStyle, text: []const u8) Allocator.Error!f32 {
    var it: GlyphIterator = .{ .lib = lib, .style = style, .text = text };
    _ = try it.advancePlain(text.len);
    while (try it.next()) |_| {}
    return it.x;
}

pub fn mask(lib: *Library, face: *Face, glyph: u16, size: f32, subpixel: u8) Allocator.Error!Rasterizer.Mask {
    const entry = try lib.masks.getOrPut(lib.gpa, .{ .face = face.index, .size_bits = @bitCast(size), .glyph = glyph, .subpixel = subpixel });
    if (!entry.found_existing) {
        errdefer lib.masks.removeByPtr(entry.key_ptr);
        var scratch: std.heap.ArenaAllocator = .init(lib.gpa);
        defer scratch.deinit();
        const path = try lib.hintedOutline(scratch.allocator(), face, glyph, size, @as(f32, @floatFromInt(subpixel)) / subpixel_steps);
        const all = std.math.maxInt(i32);
        entry.value_ptr.* = try Rasterizer.render(lib.arena.allocator(), &path, .nonzero, .{ .left = -all, .top = -all, .right = all, .bottom = all });
    }
    return entry.value_ptr.*;
}

pub fn hintedOutline(lib: *Library, arena: Allocator, face: *Face, glyph: u16, size: f32, shift: f32) Allocator.Error!Path {
    const font = face.font();
    var path: Path = .{ .gpa = arena };
    if (font.cff) |*cff| {
        try cff.addTo(&path, glyph, size, font.units_per_em, shift, !face.added.style);
        try addSynthesis(face, &path, size);
        return path;
    }
    if (face.added.style) {
        const base = try outline(arena, face, glyph, size) orelse return path;
        for (base.points.items) |*p| p[0] += shift;
        return base;
    }
    const shape = try font.load(arena, glyph);
    if (face.hinter == null) face.hinter = try .init(lib.arena.allocator(), font);
    const size_26_6: i32 = @intFromFloat(@min(size, 4096) * 64);
    try face.hinter.?.apply(arena, glyph, shape, font.units_per_em, size_26_6);
    try shape.addTo(&path, shift);
    try addSynthesis(face, &path, size);
    return path;
}

pub fn outline(arena: Allocator, face: *Face, glyph: u16, size: f32) Allocator.Error!?Path {
    const font = face.font();
    var path: Path = .{ .gpa = arena };
    if (font.cff) |*cff| {
        try cff.addTo(&path, glyph, size, font.units_per_em, 0, !face.added.style);
        try addSynthesis(face, &path, size);
        return path;
    }
    const reference = 1024;
    const shape = try font.load(arena, glyph);
    if (shape.points.len == 0) return null;
    for (shape.points) |*p| {
        p.x = @intFromFloat(@as(f32, @floatFromInt(p.x)) * reference * 64 / font.units_per_em);
        p.y = @intFromFloat(@as(f32, @floatFromInt(p.y)) * reference * 64 / font.units_per_em);
    }
    try shape.addTo(&path, 0);
    for (path.points.items) |*p| {
        p[0] *= size / reference;
        p[1] *= size / reference;
    }
    try addSynthesis(face, &path, size);
    return path;
}

pub fn picture(lib: *Library, face: *Face, glyph: u16) Allocator.Error!?Picture {
    const entry = try lib.pictures.getOrPut(lib.gpa, .{ .face = face.index, .glyph = glyph });
    if (!entry.found_existing) {
        errdefer lib.pictures.removeByPtr(entry.key_ptr);
        entry.value_ptr.* = null;
        const b = face.font().bitmap(glyph) orelse return null;
        const bitmap = png.decode(lib.arena.allocator(), b.png) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidPng => return null,
        };
        entry.value_ptr.* = .{ .levels = try bitmap.levels(lib.arena.allocator()), .ppem = b.ppem, .left = b.left, .top = b.top };
    }
    return entry.value_ptr.*;
}
