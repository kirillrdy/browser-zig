//! Finds installed fonts, matches CSS families to them, and caches glyph masks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const TrueType = @import("TrueType.zig");
const Rasterizer = @import("Rasterizer.zig");

const Library = @This();

gpa: Allocator,
io: Io,
/// Owns face records, font files and glyph masks, all kept until exit.
arena: std.heap.ArenaAllocator,
faces: std.ArrayList(*Face) = .empty,
selections: std.HashMapUnmanaged(Request, *Face, RequestContext, 80) = .empty,
fallbacks: std.AutoHashMapUnmanaged(u21, *Face) = .empty,
masks: std.AutoHashMapUnmanaged(MaskKey, Rasterizer.Mask) = .empty,
rasterizer: Rasterizer = .{},

pub const Face = struct {
    path: []const u8,
    /// Lowercase.
    family: []const u8,
    weight: u16,
    italic: bool,
    index: u32,
    state: union(enum) { unloaded, failed, loaded: TrueType } = .unloaded,

    pub fn font(f: *const Face) *const TrueType {
        return &f.state.loaded;
    }

    pub fn scale(f: *const Face, size: f32) f32 {
        return size / f.font().units_per_em;
    }
};

pub const Request = struct {
    families: []const u8,
    weight: u16,
    italic: bool,
};

const RequestContext = struct {
    pub fn hash(_: RequestContext, r: Request) u64 {
        return std.hash.Wyhash.hash(@as(u64, r.weight) << 1 | @intFromBool(r.italic), r.families);
    }
    pub fn eql(_: RequestContext, a: Request, b: Request) bool {
        return a.weight == b.weight and a.italic == b.italic and std.mem.eql(u8, a.families, b.families);
    }
};

const MaskKey = struct { face: u32, size_bits: u32, glyph: u16, subpixel: u8 };

/// Horizontal glyph positions are rounded to a fraction of a pixel.
pub const subpixel_steps = 4;

pub fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) !*Library {
    const lib = try gpa.create(Library);
    lib.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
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
    lib.rasterizer.deinit(gpa);
    lib.arena.deinit();
    gpa.destroy(lib);
}

// --- Discovery ---

fn scan(lib: *Library, environ: *const std.process.Environ.Map) !void {
    var scratch: std.heap.ArenaAllocator = .init(lib.gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
    try lib.readFontconfig(tmp, "/etc/fonts/fonts.conf", &dirs);
    if (Io.Dir.openDirAbsolute(lib.io, "/etc/fonts/conf.d", .{ .iterate = true })) |dir| {
        defer dir.close(lib.io);
        var it = dir.iterate();
        while (it.next(lib.io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
            try lib.readFontconfig(tmp, try std.fmt.allocPrint(tmp, "/etc/fonts/conf.d/{s}", .{entry.name}), &dirs);
        }
    } else |_| {}
    for ([_][]const u8{ "/usr/share/fonts", "/usr/local/share/fonts" }) |d| try dirs.put(tmp, d, {});
    if (environ.get("HOME")) |home| {
        for ([_][]const u8{ ".fonts", ".local/share/fonts" }) |d| {
            try dirs.put(tmp, try std.fmt.allocPrint(tmp, "{s}/{s}", .{ home, d }), {});
        }
    }
    for (dirs.keys()) |d| lib.scanDir(tmp, d) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => continue, // Missing or unreadable directories are normal.
    };
}

/// Pulls absolute `<dir>` entries out of a fontconfig file.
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
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".ttf")) continue;
        const full = try std.fmt.allocPrint(lib.arena.allocator(), "{s}/{s}", .{ path, entry.path });
        lib.addFace(full) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
    }
}

/// Records a font file, reading only the tables that identify it.
fn addFace(lib: *Library, path: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(lib.io, path, .{});
    defer file.close(lib.io);
    var header: [12 + 64 * 16]u8 = undefined;
    const len = try file.readPositionalAll(lib.io, &header, 0);
    const directory: TrueType.Table = .{ .bytes = header[0..len] };
    if (directory.u32At(0) != 0x00010000 and directory.u32At(0) != 0x74727565) return;

    var name_buf: [32 * 1024]u8 = undefined;
    var os2_buf: [64]u8 = undefined;
    var name: TrueType.Table = .{};
    var os2: TrueType.Table = .{};
    var has_outlines = false;
    for (0..@min(directory.u16At(4), 64)) |i| {
        const record = directory.from(12 + i * 16);
        if (record.bytes.len < 16) break;
        const tag = record.bytes[0..4];
        if (std.mem.eql(u8, tag, "glyf")) has_outlines = true;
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
    const face = try arena.create(Face);
    face.* = .{
        .path = path,
        .family = (try familyName(arena, name)) orelse return,
        .weight = if (os2.u16At(4) == 0) 400 else os2.u16At(4),
        .italic = os2.u16At(62) & 1 != 0,
        .index = @intCast(lib.faces.items.len),
    };
    try lib.faces.append(lib.gpa, face);
}

fn familyName(arena: Allocator, name: TrueType.Table) Allocator.Error!?[]const u8 {
    const strings = name.from(name.u16At(4));
    for (0..name.u16At(2)) |i| {
        const record = name.from(6 + i * 12);
        if (record.u16At(0) != 3 or record.u16At(6) != 1) continue; // Windows, family
        const text = strings.from(record.u16At(10));
        const len = @min(record.u16At(8), text.bytes.len) / 2;
        const out = try arena.alloc(u8, len);
        for (out, 0..) |*c, j| {
            const unit = text.u16At(j * 2);
            c.* = if (unit < 0x80) std.ascii.toLower(@intCast(unit)) else '?';
        }
        return out;
    }
    return null;
}

// --- Selection ---

const serif_fonts = [_][]const u8{ "liberation serif", "times new roman", "tinos", "noto serif", "dejavu serif", "freeserif" };
const sans_fonts = [_][]const u8{ "liberation sans", "arial", "arimo", "noto sans", "dejavu sans", "freesans" };
const mono_fonts = [_][]const u8{ "liberation mono", "courier new", "cousine", "noto sans mono", "dejavu sans mono", "freemono" };

/// Substitutes for generic families and for fonts the web assumes exist.
const aliases: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "serif", &serif_fonts },         .{ "times", &serif_fonts },     .{ "times new roman", &serif_fonts },
    .{ "georgia", &serif_fonts },       .{ "ui-serif", &serif_fonts },  .{ "sans-serif", &sans_fonts },
    .{ "arial", &sans_fonts },          .{ "helvetica", &sans_fonts },  .{ "helvetica neue", &sans_fonts },
    .{ "system-ui", &sans_fonts },      .{ "ui-sans-serif", &sans_fonts }, .{ "-apple-system", &sans_fonts },
    .{ "segoe ui", &sans_fonts },       .{ "verdana", &[_][]const u8{ "dejavu sans" } ++ sans_fonts },
    .{ "monospace", &mono_fonts },      .{ "courier", &mono_fonts },    .{ "courier new", &mono_fonts },
    .{ "ui-monospace", &mono_fonts },   .{ "menlo", &mono_fonts },      .{ "consolas", &mono_fonts },
});

/// Best installed face for a CSS `font-family` list.
pub fn select(lib: *Library, request: Request) Allocator.Error!*Face {
    if (lib.selections.get(request)) |face| return face;
    const face = try lib.selectUncached(request);
    // The caller's string belongs to a page, so keep a copy.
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
        if (trimmed.len > buf.len) continue;
        const family = std.ascii.lowerString(&buf, trimmed);
        if (try lib.match(family, request)) |f| return f;
        for (aliases.get(family) orelse continue) |name| if (try lib.match(name, request)) |f| return f;
    }
    for (serif_fonts ++ sans_fonts) |name| if (try lib.match(name, request)) |f| return f;
    for (lib.faces.items) |f| if (try lib.load(f)) return f;
    @panic("none of the installed fonts could be read");
}

fn match(lib: *Library, family: []const u8, request: Request) Allocator.Error!?*Face {
    var best: ?*Face = null;
    var best_score: u32 = std.math.maxInt(u32);
    for (lib.faces.items) |f| {
        if (!std.mem.eql(u8, f.family, family)) continue;
        const difference = @abs(@as(i32, f.weight) - request.weight);
        const score: u32 = difference + if (f.italic != request.italic) @as(u32, 2000) else 0;
        if (score < best_score and try lib.load(f)) {
            best = f;
            best_score = score;
        }
    }
    return best;
}

fn load(lib: *Library, face: *Face) Allocator.Error!bool {
    if (face.state == .unloaded) {
        face.state = .failed;
        const data = Io.Dir.cwd().readFileAlloc(lib.io, face.path, lib.arena.allocator(), .limited(64 << 20)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return false,
        };
        face.state = .{ .loaded = TrueType.init(data) catch return false };
    }
    return face.state == .loaded;
}

/// The face to draw `cp` with: `primary` if it has the glyph, else a fallback.
fn faceFor(lib: *Library, primary: *Face, cp: u21) Allocator.Error!*Face {
    if (cp < 0x80 or primary.font().glyphIndex(cp) != 0) return primary;
    const entry = try lib.fallbacks.getOrPut(lib.gpa, cp);
    if (!entry.found_existing) {
        entry.value_ptr.* = primary;
        for ([_][]const u8{ "dejavu sans", "freeserif", "freesans", "freemono", "noto sans", "unifont" }) |name| {
            const f = (try lib.match(name, .{ .families = "", .weight = 400, .italic = false })) orelse continue;
            if (f.font().glyphIndex(cp) != 0) {
                entry.value_ptr.* = f;
                break;
            }
        }
    }
    return entry.value_ptr.*;
}

// --- Text ---

pub const TextStyle = struct { face: *Face, size: f32, letter_spacing: f32 = 0 };

pub const Glyph = struct {
    face: *Face,
    index: u16,
    /// Pen position relative to the start of the text.
    x: f32,
};

/// Walks text glyph by glyph. Layout and painting share this, so that they agree
/// on every position. Once `next` returns null, `x` is the total width.
pub const GlyphIterator = struct {
    lib: *Library,
    style: TextStyle,
    text: []const u8,
    pos: usize = 0,
    x: f32 = 0,
    previous: ?Glyph = null,

    pub fn next(it: *GlyphIterator) Allocator.Error!?Glyph {
        while (it.pos < it.text.len) {
            const cp = decode(it.text, &it.pos);
            if (isInvisible(cp)) continue;
            const face = try it.lib.faceFor(it.style.face, cp);
            const index = face.font().glyphIndex(cp);
            const scale = face.scale(it.style.size);
            if (it.previous) |p| if (p.face == face) {
                it.x += face.font().kerning(p.index, index) * scale;
            };
            const glyph: Glyph = .{ .face = face, .index = index, .x = it.x };
            it.x += face.font().advance(index) * scale + it.style.letter_spacing;
            it.previous = glyph;
            return glyph;
        }
        return null;
    }
};

/// Decodes one codepoint; malformed bytes become U+FFFD one at a time.
pub fn decode(text: []const u8, pos: *usize) u21 {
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

fn isInvisible(cp: u21) bool {
    return switch (cp) {
        0...0x1F, 0x7F, 0xAD, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x2064, 0xFE00...0xFE0F, 0xFEFF => true,
        else => false,
    };
}

pub fn textWidth(lib: *Library, style: TextStyle, text: []const u8) Allocator.Error!f32 {
    var it: GlyphIterator = .{ .lib = lib, .style = style, .text = text };
    while (try it.next()) |_| {}
    return it.x;
}

/// Coverage mask for a glyph at a pixel size, shifted right by a subpixel step.
pub fn mask(lib: *Library, face: *Face, glyph: u16, size: f32, subpixel: u8) Allocator.Error!Rasterizer.Mask {
    const entry = try lib.masks.getOrPut(lib.gpa, .{ .face = face.index, .size_bits = @bitCast(size), .glyph = glyph, .subpixel = subpixel });
    if (!entry.found_existing) {
        errdefer lib.masks.removeByPtr(entry.key_ptr);
        const shift = @as(f32, @floatFromInt(subpixel)) / subpixel_steps;
        try face.font().outline(lib.gpa, glyph, face.scale(size), shift, &lib.rasterizer);
        entry.value_ptr.* = try lib.rasterizer.finish(lib.arena.allocator());
    }
    return entry.value_ptr.*;
}
