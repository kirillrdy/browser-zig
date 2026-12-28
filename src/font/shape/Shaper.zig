//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("../../Arena.zig");
const TrueType = @import("../TrueType.zig");
const Table = TrueType.Table;
const Outline = @import("../Outline.zig");
const Path = @import("../../Path.zig");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Tables = @import("Tables.zig");
const Plan = @import("Plan.zig");
const Applier = @import("Applier.zig");
const normalize = @import("normalize.zig");
const fallback = @import("fallback.zig");
const arabic = @import("arabic.zig");
const hangul = @import("hangul.zig");
const indic = @import("indic.zig");
const khmer = @import("khmer.zig");
const myanmar = @import("myanmar.zig");
const universal = @import("universal.zig");
const Info = Buffer.Info;
const Error = Buffer.Error;

const Shaper = @This();

arena: Arena,
font: TrueType,
tables: Tables,
selectors: Table,
plans: std.HashMapUnmanaged(Key, *Plan, KeyContext, 80) = .empty,
boxes: std.AutoHashMapUnmanaged(u32, ?Extents) = .empty,

pub const space = struct {
    pub const plain = 32;
    pub const medium = 33;
    pub const figure = 34;
    pub const punctuation = 35;
    pub const narrow = 36;
};

pub const Extents = struct { left: i32, top: i32, width: i32, height: i32 };

pub const Request = struct {
    script: unicode.Script,
    right_to_left: bool = false,
    language: []const u8 = "",
    features: []const Plan.Wanted = &.{},
};

const Key = Request;

const KeyContext = struct {
    pub fn hash(_: KeyContext, k: Key) u64 {
        var h: std.hash.Wyhash = .init(@as(u64, @backingInt(k.script)) << 1 | @intFromBool(k.right_to_left));
        h.update(k.language);
        h.update(std.mem.sliceAsBytes(k.features));
        return h.final();
    }

    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.script == b.script and a.right_to_left == b.right_to_left and std.mem.eql(u8, a.language, b.language) and std.mem.eql(u8, std.mem.sliceAsBytes(a.features), std.mem.sliceAsBytes(b.features));
    }
};

pub fn create(gpa: Allocator, font: *const TrueType) Error!*Shaper {
    const s = try gpa.create(Shaper);
    errdefer gpa.destroy(s);
    s.* = .{ .arena = .init(gpa), .font = font.*, .tables = undefined, .selectors = .{} };
    errdefer s.arena.deinit();
    const find: TrueType.Tables = .{ .file = .{ .bytes = font.data }, .directory = font.directory };
    s.tables = try .init(s.arena.allocator(), find.find("GSUB") orelse .{}, find.find("GPOS") orelse .{}, find.find("GDEF") orelse .{}, font.coordinates);
    s.selectors = selectorTable(find.find("cmap") orelse .{});
    return s;
}

pub fn destroy(s: *Shaper) void {
    const gpa = s.arena.child_allocator;
    s.arena.deinit();
    gpa.destroy(s);
}

fn selectorTable(cmap: Table) Table {
    for (0..cmap.u16At(2)) |i| {
        const t = cmap.from(cmap.u32At(4 + i * 8 + 4));
        if (cmap.u16At(4 + i * 8) == 0 and cmap.u16At(6 + i * 8) == 5 and t.u16At(0) == 14) return t;
    }
    return .{};
}

pub fn glyph(s: *const Shaper, cp: u32) ?u32 {
    if (cp > 0x10FFFF) return null;
    const g = s.font.glyphIndex(@intCast(cp));
    return if (g == 0) null else g;
}

pub fn variant(s: *const Shaper, cp: u32, selector: u32) ?u32 {
    const t = s.selectors;
    var low: usize = 0;
    var high: usize = @min(t.u32At(6), t.bytes.len / 11);
    while (low < high) {
        const middle = (low + high) / 2;
        const record = t.from(10 + middle * 11);
        const this = record.u32At(0) >> 8;
        if (this < selector) {
            low = middle + 1;
        } else if (this > selector) {
            high = middle;
        } else return s.variantIn(record, cp);
    }
    return null;
}

fn variantIn(s: *const Shaper, record: Table, cp: u32) ?u32 {
    if (record.u32At(3) != 0) {
        const t = s.selectors.from(record.u32At(3));
        for (0..@min(t.u32At(0), t.bytes.len / 4)) |i| {
            const range = t.u32At(4 + i * 4);
            if (cp >= range >> 8 and cp <= (range >> 8) + (range & 255)) return s.glyph(cp);
        }
    }
    if (record.u32At(7) != 0) {
        const t = s.selectors.from(record.u32At(7));
        for (0..@min(t.u32At(0), t.bytes.len / 5)) |i| {
            if (t.u32At(4 + i * 5) >> 8 == cp) return t.u16At(7 + i * 5);
        }
    }
    return null;
}

pub fn narrowed(v: i64) i32 {
    return @intCast(std.math.clamp(v, -1 << 28, 1 << 28));
}

pub fn advance(s: *const Shaper, g: u32) i32 {
    return @intFromFloat(@round(std.math.clamp(s.font.advance(@truncate(g)), -1e6, 1e6)));
}

pub fn unitsPerEm(s: *const Shaper) i32 {
    return @intFromFloat(s.font.units_per_em);
}

pub fn extents(s: *Shaper, g: u32) Error!?Extents {
    const a = s.arena.allocator();
    const entry = try s.boxes.getOrPut(a, g);
    if (entry.found_existing) return entry.value_ptr.*;
    entry.value_ptr.* = null;
    entry.value_ptr.* = try s.measure(@truncate(g));
    return entry.value_ptr.*;
}

fn measure(s: *Shaper, g: u16) Error!?Extents {
    var scratch: Arena = .init(s.arena.child_allocator);
    defer scratch.deinit();
    if (g >= s.font.glyph_count) return null;
    var low: [2]f32 = @splat(std.math.inf(f32));
    var high: [2]f32 = @splat(-std.math.inf(f32));
    if (s.font.cff) |*cff| {
        var path: Path = .{ .gpa = scratch.allocator() };
        try cff.addTo(&path, g, s.font.units_per_em, s.font.units_per_em, 0, false);
        for (path.points.items) |p| grow(&low, &high, p[0], -p[1]);
    } else for ((try s.font.load(scratch.allocator(), g)).points) |p| grow(&low, &high, @floatFromInt(p.x), @floatFromInt(p.y));
    if (!(low[0] <= high[0])) return .{ .left = 0, .top = 0, .width = 0, .height = 0 };
    const left = whole(low[0]);
    const top = whole(high[1]);
    return .{ .left = left, .top = top, .width = whole(high[0]) - left, .height = whole(low[1]) - top };
}

fn whole(v: f32) i32 {
    return if (std.math.isNan(v)) 0 else @intFromFloat(@round(std.math.clamp(v, -1e6, 1e6)));
}

fn grow(low: *[2]f32, high: *[2]f32, x: f32, y: f32) void {
    low.* = .{ @min(low[0], x), @min(low[1], y) };
    high.* = .{ @max(high[0], x), @max(high[1], y) };
}

pub fn planFor(s: *Shaper, request: Request) Error!*const Plan {
    if (s.plans.get(request)) |p| return p;
    const a = s.arena.allocator();
    if (s.plans.count() >= 256) s.plans.clearRetainingCapacity();
    const p = try a.create(Plan);
    p.* = try .init(a, &s.tables, .{
        .script = request.script,
        .right_to_left = request.right_to_left,
        .language = request.language,
        .features = request.features,
        .legacy_kerning = s.font.kern.bytes.len > 4,
    });
    var key = request;
    key.language = try a.dupe(u8, request.language);
    key.features = try a.dupe(Plan.Wanted, request.features);
    try s.plans.put(a, key, p);
    return p;
}

pub const Run = struct {
    font: *Shaper,
    plan: *const Plan,
    b: *Buffer,
    applier: Applier,

    pub fn wouldSubstitute(r: *Run, tag: u32, glyphs: []const u32, no_context: bool) Error!bool {
        const f = r.plan.find(tag) orelse return false;
        const stages = r.plan.stages[0];
        const start = if (f.stage[0] == 0) 0 else stages[f.stage[0] - 1].end;
        for (r.plan.lookups[0][start..stages[f.stage[0]].end]) |l| {
            if (try r.applier.wouldApply(l.index, glyphs, no_context)) return true;
        }
        return false;
    }
};

pub fn shape(s: *Shaper, b: *Buffer, request: Request) Error!void {
    const plan = try s.planFor(request);
    var r: Run = .{ .font = s, .plan = plan, .b = b, .applier = .{ .tables = &s.tables, .b = b, .positioning = false } };
    b.script = request.script;
    b.right_to_left = request.right_to_left;
    describe(b, plan.global_mask);
    b.formClusters();
    turnNative(b);
    try prepare(&r);
    try substitute(&r, request.right_to_left);
    try position(&r);
    hide(&r);
    if (plan.shaper == .arabic) try arabic.stretch(&r);
    b.right_to_left = request.right_to_left;
}

fn describe(b: *Buffer, mask: u32) void {
    const info = b.info.items;
    for (info, 0..) |*i, at| {
        i.mask = mask;
        i.describe(&b.seen);
        const cp = i.code;
        if (cp < 0x300) continue;
        const before = if (at > 0) &info[at - 1] else null;
        const continues = switch (cp) {
            0x1F3FB...0x1F3FF, 0x200D, 0xFF9E, 0xFF9F, 0xE0020...0xE007F => true,
            0x1F1E6...0x1F1FF => if (before) |p| p.code >= 0x1F1E6 and p.code <= 0x1F1FF and !p.character.continuation else false,
            0x2044 => fraction: {
                b.seen.fraction = true;
                break :fraction false;
            },
            else => if (before) |p| p.code == 0x200D and unicode.isPictographic(cp) else false,
        };
        if (!continues) continue;
        i.character.continuation = true;
        b.seen.continuations = true;
    }
}

fn turnNative(b: *Buffer) void {
    var native = b.script.isRightToLeft() orelse return;
    if (native and !b.right_to_left) {
        var has_number = false;
        for (b.info.items) |i| {
            if (i.character.category.isLetter()) break;
            has_number = has_number or i.character.category == .Nd or (i.code >= 0x1F1E6 and i.code <= 0x1F1FF);
        } else if (has_number) {
            native = false;
        }
    }
    if (native == b.right_to_left) return;
    b.reverseGraphemes();
    b.right_to_left = native;
}

fn prepare(r: *Run) Error!void {
    switch (r.plan.shaper) {
        .hangul => try hangul.prepare(r),
        .thai => try @import("thai.zig").prepare(r),
        .indic, .universal => try @import("syllables.zig").separateVowels(r.b),
        else => {},
    }
}

fn mirror(r: *Run) void {
    for (r.b.info.items) |*i| {
        const other = unicode.mirror(i.code);
        if (other != i.code and r.font.glyph(other) != null) i.code = other else i.mask |= r.plan.own.mirrored;
    }
}

fn substitute(r: *Run, is_mirrored: bool) Error!void {
    const b = r.b;
    if (is_mirrored) mirror(r);
    try normalize.run(r);
    setMasks(r);
    if (r.plan.falls_back_for_marks) fallback.recategorize(b);
    const has_classes = r.font.tables.hasClasses();
    for (b.info.items) |*i| {
        std.mem.swap(u32, &i.code, &i.glyph);
        i.lig = 0;
        i.props = if (has_classes) r.font.tables.propsOf(i.code) else if (i.character.category == .Mn and !i.isIgnorable()) Buffer.mark else Buffer.base;
    }
    try applySide(r, 0);
}

fn setMasks(r: *Run) void {
    const b = r.b;
    const own = &r.plan.own;
    if (b.seen.fraction and (own.fraction != 0 or (own.numerator != 0 and own.denominator != 0))) setFractions(r);
    switch (r.plan.shaper) {
        .arabic => arabic.setMasks(b, &own.masks),
        .hangul => hangul.setMasks(b, &own.masks),
        .indic, .khmer, .myanmar => indic.categorize(b),
        .universal => universal.setMasks(r),
        else => {},
    }
}

fn setFractions(r: *Run) void {
    const info = r.b.info.items;
    const own = &r.plan.own;
    var masks = [2]u32{ own.numerator | own.fraction, own.denominator | own.fraction };
    if (r.b.right_to_left) std.mem.swap(u32, &masks[0], &masks[1]);
    var i: usize = 0;
    while (i < info.len) : (i += 1) {
        if (info[i].code != 0x2044) continue;
        var start = i;
        var end = i + 1;
        while (start > 0 and info[start - 1].character.category == .Nd) start -= 1;
        while (end < info.len and info[end].character.category == .Nd) end += 1;
        if (start == i or end == i + 1) continue;
        for (info[start..i]) |*x| x.mask |= masks[0];
        info[i].mask |= own.fraction;
        for (info[i + 1 .. end]) |*x| x.mask |= masks[1];
        i = end - 1;
    }
}

fn applySide(r: *Run, side: usize) Error!void {
    const a = &r.applier;
    a.positioning = side == 1;
    a.refresh();
    var i: usize = 0;
    for (r.plan.stages[side]) |stage| {
        for (r.plan.lookups[side][i..stage.end]) |l| try a.run(l.index, .{
            .mask = l.mask,
            .joins_non_joiner = l.joins_non_joiner,
            .joins_joiner = l.joins_joiner,
            .random = l.random,
            .per_syllable = l.per_syllable,
        });
        i = stage.end;
        if (r.b.failed) return;
        if (try pause(r, stage.pause)) a.refresh();
    }
}

fn pause(r: *Run, p: Plan.Pause) Error!bool {
    const b = r.b;
    switch (p) {
        .none => {},
        .stretch => arabic.recordStretch(r),
        .arabic => {
            try arabic.shapeFallback(r);
            return true;
        },
        .indic_syllables => indic.findSyllables(b),
        .indic_first => return indic.reorderFirst(r),
        .indic_last => indic.reorderLast(r),
        .khmer_syllables => khmer.findSyllables(b),
        .khmer_reorder => return khmer.reorder(r),
        .myanmar_syllables => myanmar.findSyllables(b),
        .myanmar_reorder => return myanmar.reorder(r),
        .universal_syllables => universal.findSyllables(r),
        .universal_clear => universal.clearSubstituted(b),
        .universal_repha => {
            universal.recordRepha(r);
            universal.clearSubstituted(b);
        },
        .universal_prebase => universal.recordPrebase(r),
        .universal_reorder => return universal.reorder(r),
        .clear_syllables => for (b.info.items) |*i| {
            i.syllable = 0;
        },
    }
    return false;
}

fn zeroMarks(b: *Buffer, adjusts: bool) void {
    for (b.info.items, b.positions.items) |i, *p| {
        if (i.props & Buffer.mark == 0) continue;
        if (adjusts) p.x -|= p.advance;
        p.advance = 0;
    }
}

fn position(r: *Run) Error!void {
    const b = r.b;
    const plan = r.plan;
    b.positions.clearRetainingCapacity();
    try b.positions.ensureTotalCapacity(b.gpa, b.len());
    for (b.info.items) |i| b.positions.appendAssumeCapacity(.{ .advance = r.font.advance(i.code) });
    if (b.seen.spaces) fallback.spaces(r);
    const adjusts = !plan.uses_positions and !b.right_to_left;
    const zeroes = plan.shaper.zeroesMarks();
    if (zeroes == .early) zeroMarks(b, adjusts);
    if (plan.uses_positions and !b.failed) try applySide(r, 1);
    if (plan.uses_kern_table and !b.failed) kern(r);
    if (zeroes == .late) zeroMarks(b, adjusts);
    if (b.seen.ignorables) for (b.info.items, b.positions.items) |i, *p| if (i.isIgnorable()) {
        p.advance = 0;
        p.x = 0;
    };
    Applier.finishOffsets(b);
    if (plan.falls_back_for_marks and b.seen.continuations) try fallback.positionMarks(r, adjusts);
    if (b.right_to_left) b.reverse();
}

const Kerning = struct {
    table: Table,
    has_classes: bool,
    header: u16 = 6,

    fn of(k: Kerning, left: u32, right: u32) i32 {
        if (!k.has_classes) return find(k.table, left, right);
        const start = k.table.u16At(6);
        const at = @as(usize, k.offsetOf(2, left)) + k.offsetOf(4, right);
        return if (at < start or at < k.header) 0 else k.table.i16At(at - k.header);
    }

    fn offsetOf(k: Kerning, at: usize, g: u32) u16 {
        const start = k.table.u16At(at);
        if (start < k.header) return 0;
        const classes = k.table.from(start - k.header);
        const first = classes.u16At(0);
        return if (g >= first and g - first < classes.u16At(2)) classes.u16At(4 + (g - first) * 2) else 0;
    }

    fn find(t: Table, left: u32, right: u32) i32 {
        if (left > 0xFFFF or right > 0xFFFF) return 0;
        const key = left << 16 | right;
        var low: usize = 0;
        var high: usize = @min(t.u16At(0), t.bytes.len / 6);
        while (low < high) {
            const middle = (low + high) / 2;
            const pair = t.from(8 + middle * 6);
            const k = pair.u32At(0);
            if (k == key) return pair.i16At(4);
            if (k < key) low = middle + 1 else high = middle;
        }
        return 0;
    }
};

fn kern(r: *Run) void {
    const b = r.b;
    const t = r.font.font.kern;
    if (b.right_to_left) b.reverse();
    if (t.u32At(0) == 0x10000) kernApple(r, t) else if (t.u16At(0) == 0) kernPlain(r, t);
    if (b.right_to_left) b.reverse();
}

fn kernApple(r: *Run, t: Table) void {
    var at: usize = 8;
    for (0..@min(t.u32At(4), 32)) |_| {
        const coverage = t.u16At(at + 4);
        if (coverage & 0xE0FD == 0) kernWith(r, .{ .table = t.from(at + 8), .has_classes = coverage & 2 != 0, .header = 8 });
        const size = t.u32At(at);
        if (size < 8 or size > t.bytes.len) break;
        at += size;
    }
}

fn kernPlain(r: *Run, t: Table) void {
    var at: usize = 4;
    for (0..@min(t.u16At(2), 32)) |_| {
        const coverage = t.u16At(at + 4);
        if (coverage & 0xFD07 == 1) kernWith(r, .{ .table = t.from(at + 6), .has_classes = coverage & 0x200 != 0 });
        const size = t.u16At(at + 2);
        if (size < 6) break;
        at += size;
    }
}

fn kernWith(r: *Run, table: Kerning) void {
    const b = r.b;
    const mask = r.plan.own.kerning;
    const info = b.info.items;
    const pos = b.positions.items;
    r.applier.positioning = true;
    r.applier.begin(mask, Tables.ignore_marks);
    var i: usize = 0;
    while (i < info.len) {
        const j = if (info[i].mask & mask != 0) r.applier.nextUnskipped(i) else null;
        if (j == null) {
            i += 1;
            continue;
        }
        const k = table.of(info[i].code, info[j.?].code);
        const first = k >> 1;
        pos[i].advance +|= first;
        pos[j.?].advance +|= k - first;
        pos[j.?].x +|= k - first;
        i = j.?;
    }
}

fn hide(r: *Run) void {
    const b = r.b;
    if (!b.seen.ignorables) return;
    const invisible = r.font.glyph(' ') orelse return b.removeIgnorables();
    for (b.info.items) |*i| if (i.isIgnorable()) {
        i.code = invisible;
    };
}

test {
    _ = Applier;
    _ = unicode;
    _ = @import("languages.zig");
}

test "shapes several scripts" {
    const gpa = std.testing.allocator;
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "testdata/fonts/shapes.ttf", gpa, .limited(1 << 20));
    defer gpa.free(data);
    var font = try TrueType.init(data, .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try font.prepareAdvances(arena.allocator());
    const s = try create(gpa, &font);
    defer s.destroy();
    var buffer: Buffer = .{ .gpa = gpa };
    defer buffer.deinit();
    const Case = struct { unicode.Script, bool, []const u21, []const [4]i32 };
    const cases = [_]Case{
        .{ .latn, false, &.{ 'f', 'i', 'a', 0x301 }, &.{ .{ 6, 0, 400, 0 }, .{ 2, 2, 500, 0 }, .{ 11, 2, 0, 700 } } },
        .{ .arab, true, &.{ 0x628, 0x628, 0x628 }, &.{ .{ 17, 2, 610, 0 }, .{ 16, 1, 310, 0 }, .{ 15, 0, 300, 0 } } },
        .{ .hebr, true, &.{ 0x5D0, '(', 0x5D1 }, &.{ .{ 13, 2, 400, 0 }, .{ 10, 1, 220, 0 }, .{ 12, 0, 700, 0 } } },
        .{ .deva, false, &.{ 0x915, 0x94D, 0x937, 0x93F }, &.{ .{ 22, 0, 250, 0 }, .{ 21, 0, 800, 0 } } },
    };
    for (cases) |case| {
        buffer.reset(case[2].len);
        for (case[2], 0..) |c, i| try buffer.info.append(gpa, .{ .code = c, .cluster = @intCast(i) });
        try s.shape(&buffer, .{ .script = case[0], .right_to_left = case[1] });
        try std.testing.expectEqual(case[3].len, buffer.info.items.len);
        for (case[3], buffer.info.items, buffer.positions.items) |expected, info, p| try std.testing.expectEqual(expected, [4]i32{ @intCast(info.code), @intCast(info.cluster), p.advance, p.y });
    }
}
