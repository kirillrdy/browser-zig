const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const Library = @import("Library.zig");
const WebFonts = @import("WebFonts.zig");
const emoji = @import("emoji.zig");
const Table = @import("TrueType.zig").Table;
const unicode = @import("shape/unicode.zig");
const Buffer = @import("shape/Buffer.zig");
const Plan = @import("shape/Plan.zig");
const Shaper = @import("shape/Shaper.zig");
const Tables = @import("shape/Tables.zig");
const Face = Library.Face;
const Error = Allocator.Error;

const Text = @This();
const bidi = @import("../layout/bidi.zig");

gpa: Allocator,
buffer: Buffer,
shapers: std.ArrayList(*Shaper) = .empty,
features: std.HashMapUnmanaged(Features, *const Features, FeaturesContext, 80) = .empty,
features_arena: Arena,
latins: std.AutoHashMapUnmanaged([2]u32, *Latin) = .empty,
latins_arena: Arena,
fresh: Store,
stale: Store,
key: std.ArrayList(u8) = .empty,

const Store = struct {
    arena: Arena,
    runs: std.StringHashMapUnmanaged([]const Shaped) = .empty,
    size: usize = 0,

    const most = 8 << 20;
};

pub const Features = struct {
    items: []const Plan.Wanted = &.{},
    language: []const u8 = "",
    id: u32 = 0,

    pub const default: Features = .{};
};

const FeaturesContext = struct {
    pub fn hash(_: FeaturesContext, f: Features) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, f.language), std.mem.sliceAsBytes(f.items));
    }

    pub fn eql(_: FeaturesContext, a: Features, b: Features) bool {
        return std.mem.eql(u8, a.language, b.language) and std.mem.eql(u8, std.mem.sliceAsBytes(a.items), std.mem.sliceAsBytes(b.items));
    }
};

pub fn init(gpa: Allocator) Text {
    return .{
        .gpa = gpa,
        .buffer = .{ .gpa = gpa },
        .features_arena = .init(gpa),
        .latins_arena = .init(gpa),
        .fresh = .{ .arena = .init(gpa) },
        .stale = .{ .arena = .init(gpa) },
    };
}

pub fn deinit(t: *Text) void {
    for (t.shapers.items) |s| s.destroy();
    t.shapers.deinit(t.gpa);
    t.buffer.deinit();
    t.features.deinit(t.gpa);
    t.features_arena.deinit();
    t.latins.deinit(t.gpa);
    t.latins_arena.deinit();
    t.key.deinit(t.gpa);
    for ([_]*Store{ &t.fresh, &t.stale }) |s| {
        s.runs.deinit(t.gpa);
        s.arena.deinit();
    }
}

pub fn intern(t: *Text, wanted: Features) Error!*const Features {
    if (wanted.items.len == 0 and wanted.language.len == 0) return &Features.default;
    if (t.features.get(wanted)) |f| return f;
    if (t.features.count() >= 4096) return &Features.default;
    const a = t.features_arena.allocator();
    const f = try a.create(Features);
    f.* = .{ .items = try a.dupe(Plan.Wanted, wanted.items), .language = try a.dupe(u8, wanted.language), .id = t.features.count() + 1 };
    try t.features.put(t.gpa, f.*, f);
    return f;
}

fn shaperOf(lib: *Library, face: *Face) Error!*Shaper {
    if (face.shaper) |s| return s;
    const t = &lib.text;
    const s = try Shaper.create(t.gpa, face.font());
    errdefer s.destroy();
    try t.shapers.append(t.gpa, s);
    face.shaper = s;
    return s;
}

pub const Latin = struct {
    face: *Face,
    features: *const Features,
    index: [128]u16,
    advance: [128]f32,
    is_active: [128]bool = @splat(true),
    ligates: [128]u128 = @splat(0),
    has_wide_context: bool = false,
    kerning: [128][128]i16 = @splat(@splat(unknown)),
    edges: std.AutoHashMapUnmanaged(u32, i16) = .empty,

    const unknown = std.math.minInt(i16);
    const first = 0x20;
    const last = 0x7E;

    fn of(lib: *Library, style: *const Library.TextStyle) Error!*Latin {
        const face = style.face;
        const is_default = style.features.id == 0;
        if (is_default) if (face.latin) |l| return l;
        const t = &lib.text;
        const key = [2]u32{ face.index, style.features.id };
        if (!is_default) {
            if (t.latins.get(key)) |l| return l;
            if (t.latins.count() >= 256) {
                t.latins.clearRetainingCapacity();
                _ = t.latins_arena.reset(.free_all);
            }
        }
        const a = if (is_default) lib.arena.allocator() else t.latins_arena.allocator();
        const l = try a.create(Latin);
        l.* = .{ .face = face, .features = style.features, .index = undefined, .advance = undefined };
        for (&l.index, &l.advance, 0..) |*index, *advance, cp| {
            index.* = face.font().glyphIndex(@intCast(cp));
            advance.* = face.font().advance(index.*);
        }
        try l.examine(lib);
        if (is_default) face.latin = l else try t.latins.put(t.gpa, key, l);
        return l;
    }

    fn request(l: *const Latin) Shaper.Request {
        return .{ .script = .latn, .language = l.features.language, .features = l.features.items };
    }

    fn examine(l: *Latin, lib: *Library) Error!void {
        const s = try shaperOf(lib, l.face);
        for (first..last + 1) |c| {
            if (l.index[c] == 0 or l.face.font().bitmap(l.index[c]) != null) continue;
            const b = try shapeCodes(lib, s, &.{@intCast(c)}, l.request());
            if (b.len() != 1 or b.info.items[0].code != l.index[c]) continue;
            const p = b.positions.items[0];
            l.is_active[c] = p.x != 0 or p.y != 0 or p.advance != @as(i32, @round(l.advance[c]));
        }
        const plan = try s.planFor(l.request());
        for (0..2) |side| for (plan.lookups[side]) |entry| {
            if (entry.mask & plan.global_mask == 0) continue;
            const lookup = try s.tables.sides[side].lookup(s.tables.arena, entry.index, side == 1) orelse continue;
            for (lookup.parts) |*part| l.examinePart(lookup, part, side == 1);
        };
    }

    fn examinePart(l: *Latin, lookup: *const Tables.Lookup, part: *const Tables.Lookup.Part, is_positioning: bool) void {
        const is_context = if (is_positioning) part.kind == 7 or part.kind == 8 else part.kind == 5 or part.kind == 6 or part.kind == 8;
        if (is_context and seesSpace(part, l.index[' '], is_positioning)) l.has_wide_context = true;
        if (is_positioning and part.kind >= 4 and part.kind <= 6) return;
        if (is_positioning and part.kind == 2 and part.table.u16At(6) == 0) return;
        for (first..last + 1) |c| {
            const g = l.index[c];
            if (l.is_active[c] or !part.digest.mayHave(g)) continue;
            const at = Tables.coverage(part.starts, g) orelse continue;
            if (is_positioning or part.kind != 4 or lookup.flags & (Tables.ignore_bases | Tables.ignore_ligatures) != 0) {
                l.is_active[c] = true;
            } else l.examineLigatures(c, Tables.child(part.table, 6 + at * 2));
        }
        if (l.is_active[' '] or l.ligates[' '] != 0) l.has_wide_context = true;
    }

    fn examineLigatures(l: *Latin, c: usize, set: Table) void {
        for (0..@min(set.u16At(0), set.bytes.len / 2)) |i| {
            const ligature = Tables.child(set, 2 + i * 2);
            if (ligature.u16At(2) < 2) {
                l.is_active[c] = true;
                return;
            }
            const second = ligature.u16At(4);
            for (first..last + 1) |d| if (l.index[d] == second) {
                l.ligates[c] |= @as(u128, 1) << @intCast(d);
                if (d == ' ') l.has_wide_context = true;
            };
        }
    }

    fn kern(l: *Latin, lib: *Library, left: u8, right: u8) Error!f32 {
        const v = &l.kerning[left][right];
        if (v.* == unknown) v.* = try l.between(lib, left, right);
        return @floatFromInt(v.*);
    }

    fn between(l: *Latin, lib: *Library, left: u32, right: u32) Error!i16 {
        const s = try shaperOf(lib, l.face);
        var sum: i32 = 0;
        for ([_][]const u32{ &.{ left, right }, &.{left}, &.{right} }, 0..) |codes, i| {
            const b = try shapeCodes(lib, s, codes, l.request());
            for (b.positions.items) |p| sum += if (i == 0) p.advance else -p.advance;
        }
        return @intCast(std.math.clamp(sum, unknown + 1, std.math.maxInt(i16)));
    }

    fn edge(l: *Latin, lib: *Library, left: u32, right: u32) Error!f32 {
        if (left < 0x80 and right < 0x80) return l.kern(lib, @intCast(left), @intCast(right));
        const key = if (left == ' ') right << 1 else left << 1 | 1;
        if (l.edges.get(key)) |v| return @floatFromInt(v);
        const cp = if (left == ' ') right else left;
        const v = if (l.face.font().glyphIndex(@intCast(cp)) == 0) 0 else try l.between(lib, left, right);
        const a = if (l.features.id == 0) lib.arena.allocator() else lib.text.latins_arena.allocator();
        try l.edges.put(a, key, v);
        return @floatFromInt(v);
    }
};

fn seesSpace(part: *const Tables.Lookup.Part, space: u16, is_positioning: bool) bool {
    const t = part.table;
    const is_chain = part.kind != @as(u16, if (is_positioning) 7 else 5);
    const is_reverse = !is_positioning and part.kind == 8;
    if (is_reverse) {
        const back: usize = t.u16At(4);
        const ahead = 6 + back * 2;
        return anyCovers(t, 6, back, space) or anyCovers(t, ahead + 2, t.u16At(ahead), space);
    }
    switch (part.format) {
        2 => {
            if (!is_chain) return Tables.classOf(Tables.child(t, 4), space) != 0;
            for ([_]usize{ 4, 6, 8 }) |at| if (Tables.classOf(Tables.child(t, at), space) != 0) return true;
            return false;
        },
        3 => {
            if (!is_chain) return anyCovers(t, 6, t.u16At(2), space);
            var at: usize = 2;
            for (0..3) |_| {
                const count: usize = t.u16At(at);
                if (anyCovers(t, at + 2, count, space)) return true;
                at += 2 + count * 2;
            }
            return false;
        },
        else => return true,
    }
}

fn anyCovers(t: Table, start: usize, count: usize, glyph: u16) bool {
    for (0..@min(count, t.bytes.len / 2)) |i| if (Tables.coverage(Tables.child(t, start + i * 2), glyph) != null) return true;
    return false;
}

fn shapeCodes(lib: *Library, s: *Shaper, codes: []const u32, request: Shaper.Request) Error!*Buffer {
    const b = &lib.text.buffer;
    b.reset(codes.len);
    for (codes, 0..) |c, i| try b.info.append(b.gpa, .{ .code = c, .cluster = @intCast(i) });
    try s.shape(b, request);
    return b;
}

const Shaped = struct {
    face: *Face,
    index: u16,
    is_picture: bool = false,
    is_spaced: bool = false,
    cluster: u32,
    advance: f32,
    x: f32,
    y: f32,
};

const Letter = struct { cp: u21, at: u32 };

const Span = struct { start: usize, end: usize, face: *Face, script: unicode.Script };

fn isControl(cp: u21) bool {
    return switch (cp) {
        0...0x1F, 0x7F...0x9F, 0x2028, 0x2029 => true,
        else => false,
    };
}

fn clusterEnd(letters: []const Letter, start: usize) usize {
    var i = start + 1;
    const cp = letters[start].cp;
    if (cp >= 0x1F1E6 and cp <= 0x1F1FF and i < letters.len and letters[i].cp >= 0x1F1E6 and letters[i].cp <= 0x1F1FF) i += 1;
    while (i < letters.len) : (i += 1) {
        const joined = letters[i - 1].cp == 0x200D and unicode.isPictographic(letters[i].cp);
        if (!joined and !unicode.continuesCluster(letters[i].cp)) break;
    }
    return i;
}

fn chooseFace(lib: *Library, style: *const Library.TextStyle, cluster: []const Letter) Error!*Face {
    const base = cluster[0].cp;
    var as_emoji = emoji.isPicture(base);
    if (cluster.len > 1) switch (cluster[1].cp) {
        0xFE0F, 0x20E3 => as_emoji = true,
        0xFE0E => as_emoji = false,
        else => {},
    };
    const face = try faceOf(lib, style, base, as_emoji);
    if (as_emoji) return face;
    for (cluster[1..], 1..) |mark, i| {
        if (unicode.isIgnorable(mark.cp) or face.font().glyphIndex(mark.cp) != 0) continue;
        if (i == 1) if (unicode.compose(base, mark.cp)) |whole| if (face.font().glyphIndex(@intCast(whole)) != 0) continue;
        const other = try faceOf(lib, style, mark.cp, false);
        return if (other.font().glyphIndex(base) != 0 and other.font().glyphIndex(mark.cp) != 0) other else face;
    }
    return face;
}

fn faceOf(lib: *Library, style: *const Library.TextStyle, cp: u21, as_emoji: bool) Error!*Face {
    return if (style.web) |w| w.faceFor(cp, as_emoji) else lib.faceFor(style.face, cp, as_emoji);
}

fn scriptOf(cluster: []const Letter) unicode.Script {
    for (cluster) |l| {
        const s = unicode.script(l.cp);
        if (!s.isWeak()) return s;
    }
    return .zyyy;
}

fn itemize(lib: *Library, a: Allocator, style: *const Library.TextStyle, letters: []const Letter, before: unicode.Script) Error![]Span {
    var spans: std.ArrayList(Span) = .empty;
    var script = before;
    if (script.isWeak()) script = for (letters) |l| {
        const s = unicode.script(l.cp);
        if (!s.isWeak()) break s;
    } else .latn;
    var i: usize = 0;
    while (i < letters.len) {
        const end = clusterEnd(letters, i);
        const own = scriptOf(letters[i..end]);
        if (!own.isWeak()) script = own;
        const ignorable = unicode.isIgnorable(letters[i].cp);
        const face = if (ignorable and spans.items.len > 0) spans.items[spans.items.len - 1].face else try chooseFace(lib, style, letters[i..end]);
        const last = if (spans.items.len > 0) &spans.items[spans.items.len - 1] else null;
        if (last != null and last.?.face == face and last.?.script == script) {
            last.?.end = end;
        } else try spans.append(a, .{ .start = i, .end = end, .face = face, .script = script });
        i = end;
    }
    return spans.items;
}

fn isCursive(script: unicode.Script) bool {
    return switch (script) {
        .arab, .syrc, .mong, .nkoo, .mand, .phag, .adlm, .rohg => true,
        else => false,
    };
}

fn shapeSpan(lib: *Library, a: Allocator, out: *std.ArrayList(Shaped), style: *const Library.TextStyle, text: []const u8, letters: []const Letter, span: Span) Error!void {
    const s = try shaperOf(lib, span.face);
    const b = &lib.text.buffer;
    b.reset(span.end - span.start);
    for (letters[span.start..span.end]) |l| try b.info.append(b.gpa, .{ .code = l.cp, .cluster = l.at });
    var context: [2][5]u32 = undefined;
    const before = letters[span.start -| 5..span.start];
    const after = letters[span.end..@min(letters.len, span.end + 5)];
    for (before, context[0][0..before.len]) |l, *c| c.* = l.cp;
    for (after, context[1][0..after.len]) |l, *c| c.* = l.cp;
    b.before = context[0][0..before.len];
    b.after = context[1][0..after.len];
    if (before.len == 0 and style.around[0] != 0) b.before = &.{style.around[0]};
    if (after.len == 0 and style.around[1] != 0) b.after = &.{style.around[1]};
    try s.shape(b, .{ .script = span.script, .right_to_left = style.is_rtl, .language = style.features.language, .features = style.features.items });
    const font = span.face.font();
    const info = b.info.items;
    try out.ensureUnusedCapacity(a, info.len);
    for (info, b.positions.items, 0..) |*i, p, n| {
        var g: Shaped = .{
            .face = span.face,
            .index = @truncate(i.code),
            .cluster = i.cluster,
            .advance = @floatFromInt(p.advance),
            .x = @floatFromInt(p.x),
            .y = @floatFromInt(p.y),
        };
        if (font.bitmaps != null) if (font.bitmap(g.index)) |m| {
            g.is_picture = true;
            g.advance = m.advance / m.ppem;
        };
        const ends = n + 1 == info.len or info[n + 1].cluster != i.cluster;
        g.is_spaced = ends and (text[i.cluster] == ' ' or !isCursive(span.script)) and !(i.isIgnorable() and p.advance == 0);
        out.appendAssumeCapacity(g);
    }
}

fn shapeText(lib: *Library, a: Allocator, style: *const Library.TextStyle, text: []const u8, before: unicode.Script) Error![]const Shaped {
    var scratch: Arena = .init(lib.gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var letters: std.ArrayList(Letter) = .empty;
    try letters.ensureTotalCapacity(tmp, text.len);
    var pos: usize = 0;
    while (pos < text.len) {
        const at: u32 = @intCast(pos);
        const cp = Library.decode(text, &pos);
        if (!isControl(cp)) letters.appendAssumeCapacity(.{ .cp = cp, .at = at });
    }
    const spans = try itemize(lib, tmp, style, letters.items, before);
    if (style.is_rtl) std.mem.reverse(Span, spans);
    var out: std.ArrayList(Shaped) = .empty;
    for (spans) |span| try shapeSpan(lib, tmp, &out, style, text, letters.items, span);
    return a.dupe(Shaped, out.items);
}

fn shaped(lib: *Library, style: *const Library.TextStyle, text: []const u8, before: unicode.Script) Error![]const Shaped {
    const t = &lib.text;
    t.key.clearRetainingCapacity();
    const web: u64 = if (style.web) |w| w.id else 0;
    try t.key.appendSlice(t.gpa, std.mem.asBytes(&[4]u32{ style.face.index, style.features.id, @truncate(web), @truncate(web >> 32) }));
    try t.key.appendSlice(t.gpa, &.{ @backingInt(before), @intFromBool(style.is_rtl) });
    for (style.around) |c| try t.key.appendSlice(t.gpa, &.{ @truncate(c), @truncate(c >> 8), @truncate(c >> 16) });
    try t.key.appendSlice(t.gpa, text);
    if (t.fresh.runs.get(t.key.items)) |run| return run;
    if (t.fresh.size > Store.most) {
        std.mem.swap(Store, &t.fresh, &t.stale);
        t.fresh.runs.clearRetainingCapacity();
        _ = t.fresh.arena.reset(.free_all);
        t.fresh.size = 0;
    }
    const a = t.fresh.arena.allocator();
    const key = try a.dupe(u8, t.key.items);
    const run = if (t.stale.runs.get(key)) |old| try a.dupe(Shaped, old) else try shapeText(lib, a, style, text, before);
    try t.fresh.runs.put(t.gpa, key, run);
    t.fresh.size += key.len + run.len * @sizeOf(Shaped) + 64;
    return run;
}

pub const GlyphIterator = struct {
    lib: *Library,
    style: Library.TextStyle,
    text: []const u8,
    pos: usize = 0,
    x: f32 = 0,
    letter: u8 = 0,
    latin: ?*Latin = null,
    scale: f32 = 0,
    plain_end: usize = 0,
    script: unicode.Script = .zyyy,
    run: []const Shaped = &.{},
    run_start: usize = 0,
    run_end: usize = 0,
    at: usize = 0,
    tail: u21 = 0,

    pub fn advancePlain(it: *GlyphIterator, limit: usize) Error!?f32 {
        if (it.at < it.run.len or it.pos >= limit) return null;
        if (it.latin == null) {
            it.latin = try .of(it.lib, &it.style);
            it.scale = it.style.face.advanceScale(it.style.size);
        }
        if (it.pos >= it.plain_end) {
            if (it.text[it.pos] < 0x20) return null;
            const is_plain = !it.style.is_rtl and if (it.style.web) |w| w.is_plain else true;
            if (!is_plain) return null;
            it.plain_end = it.plainEnd();
        }
        const end = @min(limit, it.plain_end);
        if (it.pos >= end) return null;
        const l = it.latin.?;
        const scale = it.scale;
        const spacing = it.style.letter_spacing;
        var x = it.x;
        var letter = it.letter;
        var pos = it.pos;
        var lead: f32 = 0;
        const start = pos;
        while (pos < end) : (pos += 1) {
            const c = it.text[pos];
            if (letter != 0) {
                const k = l.kerning[letter][c];
                const dx = (if (k != Latin.unknown) @as(f32, @floatFromInt(k)) else try l.kern(it.lib, letter, c)) * scale;
                x += dx;
                if (pos == start) lead = dx;
            }
            x += spacing + l.advance[c] * scale;
            letter = c;
        }
        it.x = x;
        it.letter = letter;
        it.pos = pos;
        return lead;
    }

    pub fn next(it: *GlyphIterator) Error!?Library.Glyph {
        while (true) {
            if (it.at < it.run.len) return try it.nextShaped();
            if (it.pos >= it.text.len) return null;
            if (it.pos < it.plain_end) return try it.nextPlain();
            if (it.latin == null) {
                it.latin = try .of(it.lib, &it.style);
                it.scale = it.style.face.advanceScale(it.style.size);
            }
            if (it.text[it.pos] < 0x20) {
                it.pos += 1;
                it.letter = 0;
                continue;
            }
            const is_plain = !it.style.is_rtl and if (it.style.web) |w| w.is_plain else true;
            if (is_plain) it.plain_end = it.plainEnd();
            if (it.pos >= it.plain_end) try it.startRun(is_plain);
        }
    }

    fn plainEnd(it: *const GlyphIterator) usize {
        const l = it.latin.?;
        var word = it.pos;
        var previous: u7 = 0;
        for (it.text[it.pos..], it.pos..) |c, i| {
            if (c < 0x20) return i;
            if (c > 0x7E or l.is_active[c] or l.ligates[previous] >> @intCast(c) & 1 != 0) return if (l.has_wide_context) it.pos else word;
            previous = @intCast(c);
            if (c == ' ') word = i + 1;
        }
        return it.text.len;
    }

    fn nextPlain(it: *GlyphIterator) Error!Library.Glyph {
        const l = it.latin.?;
        const c = it.text[it.pos];
        if (it.letter != 0) it.x += try l.kern(it.lib, it.letter, c) * it.scale;
        const glyph: Library.Glyph = .{ .face = it.style.face, .index = l.index[c], .x = it.x, .cluster = @intCast(it.pos) };
        it.x += it.style.letter_spacing + l.advance[c] * it.scale;
        it.pos += 1;
        it.letter = c;
        return glyph;
    }

    fn startRun(it: *GlyphIterator, is_plain: bool) Error!void {
        const l = it.latin.?;
        const rest = it.text[it.pos..];
        var length = rest.len;
        if (!it.style.is_rtl and !l.has_wide_context) for (rest, 0..) |c, i| if (c < 0x20 or (c == ' ' and i > 0)) {
            length = i;
            break;
        };
        const word = rest[0..length];
        if (is_plain and it.letter == ' ') {
            var start: usize = 0;
            const cp = Library.decode(word, &start);
            it.x += try l.edge(it.lib, ' ', cp) * it.scale;
        }
        it.run = try shaped(it.lib, &it.style, word, it.script);
        it.at = 0;
        it.run_start = it.pos;
        it.run_end = it.pos + length;
        if (it.run.len == 0) it.pos = it.run_end;
        try it.rememberEnd(word, is_plain and it.run_end < it.text.len and it.text[it.run_end] == ' ');
    }

    fn rememberEnd(it: *GlyphIterator, word: []const u8, meets_space: bool) Error!void {
        it.letter = 0;
        var i = word.len;
        var final = true;
        while (i > 0) {
            i -= 1;
            while (i > 0 and word[i] & 0xC0 == 0x80) i -= 1;
            var end = i;
            const cp = Library.decode(word, &end);
            if (final and meets_space) it.tail = cp;
            final = false;
            const script = unicode.script(cp);
            if (script.isWeak()) continue;
            it.script = script;
            return;
        }
    }

    fn nextShaped(it: *GlyphIterator) Error!Library.Glyph {
        const g = &it.run[it.at];
        const scale = if (g.is_picture) it.style.size else g.face.advanceScale(it.style.size);
        const offset = g.face.advanceScale(it.style.size);
        const glyph: Library.Glyph = .{ .face = g.face, .index = g.index, .x = it.x + g.x * offset, .y = -g.y * offset, .cluster = @intCast(it.run_start + g.cluster) };
        it.x += g.advance * scale;
        if (g.is_spaced) it.x += it.style.letter_spacing;
        it.at += 1;
        it.pos = if (it.at == it.run.len) it.run_end else if (it.style.is_rtl) it.run_start else @max(it.pos, it.run_start + it.run[it.at].cluster);
        if (it.at == it.run.len and it.tail != 0) {
            it.x += try it.latin.?.edge(it.lib, it.tail, ' ') * it.scale;
            it.tail = 0;
        }
        return glyph;
    }
};

pub const Cluster = struct { start: usize, end: usize, x: f32, width: f32 };

pub fn clusters(lib: *Library, a: Allocator, style: Library.TextStyle, text: []const u8) Error![]Cluster {
    var out: std.ArrayList(Cluster) = .empty;
    var it: GlyphIterator = .{ .lib = lib, .style = style, .text = text };
    while (true) {
        const before = it.x;
        const g = try it.next() orelse break;
        const last = if (out.items.len > 0) &out.items[out.items.len - 1] else null;
        if (last != null and last.?.start == g.cluster) {
            last.?.width = it.x - last.?.x;
        } else try out.append(a, .{ .start = g.cluster, .end = text.len, .x = before, .width = it.x - before });
    }
    const all = out.items;
    if (style.is_rtl) std.mem.reverse(Cluster, all);
    if (all.len > 0) all[0].start = 0;
    for (all[0..all.len -| 1], all[@min(1, all.len)..]) |*c, n| c.end = @max(c.start, n.start);
    return all;
}

fn letterCount(text: []const u8) usize {
    var pos: usize = 0;
    var count: usize = 0;
    while (pos < text.len) {
        const cp = Library.decode(text, &pos);
        if (count == 0 or !unicode.continuesCluster(cp)) count += 1;
    }
    return count;
}

fn placeIn(style: *const Library.TextStyle, text: []const u8, c: Cluster, offset: usize) f32 {
    const whole = letterCount(text[c.start..c.end]);
    const part = if (offset >= c.end) whole else letterCount(text[c.start..@max(c.start, offset)]);
    const share = if (whole == 0) 0 else c.width * @as(f32, @floatFromInt(part)) / @as(f32, @floatFromInt(whole));
    return if (style.is_rtl) c.x + c.width - share else c.x + share;
}

pub fn caret(lib: *Library, style: Library.TextStyle, text: []const u8, offset: usize) Error!f32 {
    var arena: Arena = .init(lib.gpa);
    defer arena.deinit();
    const all = try clusters(lib, arena.allocator(), style, text);
    for (all) |c| if (offset < c.end) return placeIn(&style, text, c, offset);
    return if (all.len == 0) 0 else placeIn(&style, text, all[all.len - 1], text.len);
}

pub fn offsetAt(lib: *Library, style: Library.TextStyle, text: []const u8, x: f32) Error!usize {
    var arena: Arena = .init(lib.gpa);
    defer arena.deinit();
    var best: usize = 0;
    var distance = std.math.inf(f32);
    for (try clusters(lib, arena.allocator(), style, text)) |c| {
        var pos = c.start;
        while (true) {
            const d = @abs(placeIn(&style, text, c, pos) - x);
            if (d < distance) {
                distance = d;
                best = pos;
            }
            if (pos >= c.end) break;
            pos = nextLetter(text, pos, c.end);
        }
    }
    return best;
}

fn nextLetter(text: []const u8, start: usize, end: usize) usize {
    var pos = start;
    _ = Library.decode(text, &pos);
    while (pos < end) {
        var after = pos;
        if (!unicode.continuesCluster(Library.decode(text, &after))) break;
        pos = after;
    }
    return @min(pos, end);
}

pub const Part = struct { start: usize, text: []const u8, style: Library.TextStyle, x: f32, width: f32 };

pub fn line(lib: *Library, a: Allocator, style: Library.TextStyle, text: []const u8, direction: ?u1) Error![]Part {
    if ((direction orelse 0) == 0 and !bidi.isRightToLeft(text)) {
        const only = try a.alloc(Part, 1);
        only[0] = .{ .start = 0, .text = text, .style = style, .x = 0, .width = try lib.textWidth(style, text) };
        return only;
    }
    var chars: std.ArrayList(bidi.Char) = .empty;
    var pos: usize = 0;
    while (pos < text.len) try chars.append(a, .of(Library.decode(text, &pos)));
    _ = try bidi.resolve(a, chars.items, direction);
    var levels: std.ArrayList(u8) = .empty;
    var starts: std.ArrayList(usize) = .empty;
    pos = 0;
    for (chars.items) |c| {
        if (levels.getLastOrNull() != c.level) {
            try levels.append(a, c.level);
            try starts.append(a, pos);
        }
        _ = Library.decode(text, &pos);
    }
    const order = try a.alloc(u32, levels.items.len);
    bidi.reorder(levels.items, order);
    const parts = try a.alloc(Part, order.len);
    var x: f32 = 0;
    for (parts, order) |*p, i| {
        const end = if (i + 1 < starts.items.len) starts.items[i + 1] else text.len;
        var own = style;
        own.is_rtl = levels.items[i] & 1 == 1;
        const string = text[starts.items[i]..end];
        p.* = .{ .start = starts.items[i], .text = string, .style = own, .x = x, .width = try lib.textWidth(own, string) };
        x += p.width;
    }
    return parts;
}

pub fn widthOf(parts: []const Part) f32 {
    return if (parts.len == 0) 0 else parts[parts.len - 1].x + parts[parts.len - 1].width;
}

pub fn caretIn(lib: *Library, parts: []const Part, offset: usize) Error!f32 {
    for (parts) |p| if (offset >= p.start and offset < p.start + p.text.len) return p.x + try caret(lib, p.style, p.text, offset - p.start);
    for (parts) |p| if (offset == p.start + p.text.len) return p.x + try caret(lib, p.style, p.text, p.text.len);
    return 0;
}
