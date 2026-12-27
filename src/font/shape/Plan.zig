//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Table = @import("../TrueType.zig").Table;
const Tables = @import("Tables.zig");
const unicode = @import("unicode.zig");
const languages = @import("languages.zig");
const tagOf = unicode.tagOf;
const Script = unicode.Script;

const Plan = @This();

script: Script,
right_to_left: bool,
shaper: Shaper,
features: []const Feature,
lookups: [2][]const Lookup,
stages: [2][]const Stage,
chosen: [2]u32,
found: [2]bool,
global_mask: u32,
own: Own,
marks_in_table: bool,
uses_positions: bool,
uses_kern_table: bool,
falls_back_for_marks: bool,

pub const Shaper = enum {
    plain,
    arabic,
    hebrew,
    hangul,
    thai,
    indic,
    khmer,
    myanmar,
    universal,

    pub fn zeroesMarks(s: Shaper) enum { never, early, late } {
        return switch (s) {
            .plain, .arabic, .hebrew, .thai => .late,
            .hangul, .indic, .khmer => .never,
            .myanmar, .universal => .early,
        };
    }

    pub fn fallsBack(s: Shaper) bool {
        return switch (s) {
            .plain, .arabic, .hebrew, .hangul => true,
            else => false,
        };
    }

    fn of(script: Script, chosen: u32) Shaper {
        const is_generic = chosen == tagOf("DFLT") or chosen == tagOf("latn");
        return switch (script) {
            .arab => .arabic,
            .syrc => if (chosen == comptime tagOf("DFLT")) .plain else .arabic,
            .thai, .laoo => .thai,
            .hang => .hangul,
            .hebr => .hebrew,
            .beng, .deva, .gujr, .guru, .knda, .mlym, .orya, .taml, .telu => if (is_generic) .plain else if (chosen & 0xFF == '3') .universal else .indic,
            .khmr => .khmer,
            .mymr => if (is_generic or chosen == comptime tagOf("mymr")) .plain else .myanmar,
            else => if (script.isUniversal() and !is_generic) .universal else .plain,
        };
    }
};

pub const Own = struct {
    masks: [16]u32 = @splat(0),
    needs_fallback: bool = false,
    is_old: bool = false,
    fraction: u32 = 0,
    numerator: u32 = 0,
    denominator: u32 = 0,
    mirrored: u32 = 0,
    kerning: u32 = 0,
};

pub const Feature = struct {
    tag: u32,
    index: [2]u16,
    stage: [2]u16,
    shift: u5,
    mask: u32,
    flags: Flags,
    needs_fallback: bool,
};

pub const Lookup = struct {
    index: u16,
    mask: u32,
    joins_non_joiner: bool = true,
    joins_joiner: bool = true,
    random: bool = false,
    per_syllable: bool = false,
};

pub const Pause = enum { none, stretch, arabic, indic_syllables, indic_first, indic_last, khmer_syllables, khmer_reorder, myanmar_syllables, myanmar_reorder, universal_syllables, universal_clear, universal_repha, universal_prebase, universal_reorder, clear_syllables };

pub const Stage = struct { end: usize, pause: Pause };

pub const Flags = packed struct {
    global: bool = false,
    fallback: bool = false,
    manual_non_joiner: bool = false,
    manual_joiner: bool = false,
    random: bool = false,
    per_syllable: bool = false,
};

pub const Wanted = struct { tag: u32, value: u32 };

const global_shift = 31;
const global_bit: u32 = 1 << global_shift;

pub const Builder = struct {
    arena: Allocator,
    tables: *Tables,
    script: Script,
    items: std.ArrayList(Item) = .empty,
    stage: [2]u16 = @splat(0),
    pauses: [2]std.ArrayList(Pause) = @splat(.empty),
    languages: [2]Table,
    lookup_budget: usize = 1 << 16,

    const Item = struct { tag: u32, order: usize, max: u32, flags: Flags, default: u32, stage: [2]u16 };

    pub fn add(b: *Builder, tag: u32, flags: Flags, value: u32) Allocator.Error!void {
        if (tag == 0) return;
        try b.items.append(b.arena, .{
            .tag = tag,
            .order = b.items.items.len,
            .max = value,
            .flags = flags,
            .default = if (flags.global) value else 0,
            .stage = b.stage,
        });
    }

    pub fn masked(b: *Builder, tag: u32, flags: Flags) Allocator.Error!void {
        return b.add(tag, flags, 1);
    }

    pub fn enable(b: *Builder, tag: u32, flags: Flags) Allocator.Error!void {
        var all = flags;
        all.global = true;
        return b.add(tag, all, 1);
    }

    pub fn disable(b: *Builder, tag: u32) Allocator.Error!void {
        return b.add(tag, .{ .global = true }, 0);
    }

    pub fn pause(b: *Builder, p: Pause) Allocator.Error!void {
        return b.pauseSide(0, p);
    }

    fn pauseSide(b: *Builder, side: usize, p: Pause) Allocator.Error!void {
        try b.pauses[side].append(b.arena, p);
        b.stage[side] += 1;
    }

    pub fn hasFeature(b: *Builder, tag: u32) bool {
        for (&b.tables.sides, b.languages) |*side, language| if (side.feature(language, tag) != Tables.none) return true;
        return false;
    }

    fn earlier(_: void, a: Item, b: Item) bool {
        return if (a.tag == b.tag) a.order < b.order else a.tag < b.tag;
    }

    fn merge(b: *Builder) void {
        const items = b.items.items;
        std.mem.sort(Item, items, {}, earlier);
        var j: usize = 0;
        for (items[1..]) |item| {
            const to = &items[j];
            if (item.tag != to.tag) {
                j += 1;
                items[j] = item;
                continue;
            }
            if (item.flags.global) {
                to.flags.global = true;
                to.max = item.max;
                to.default = item.default;
            } else {
                to.flags.global = false;
                to.max = @max(to.max, item.max);
            }
            to.flags.fallback = to.flags.fallback or item.flags.fallback;
            for (&to.stage, item.stage) |*s, o| s.* = @min(s.*, o);
        }
        b.items.shrinkRetainingCapacity(j + 1);
    }

    fn addLookups(b: *Builder, out: *std.ArrayList(Lookup), side: usize, feature: u16, l: Lookup) Allocator.Error!void {
        if (feature == Tables.none) return;
        const s = &b.tables.sides[side];
        const t = s.featureTable(feature);
        for (0..@min(t.u16At(2), t.bytes.len / 2)) |i| {
            if (b.lookup_budget == 0) return;
            b.lookup_budget -= 1;
            const index = t.u16At(4 + i * 2);
            if (index >= s.lookups.len) continue;
            var copy = l;
            copy.index = index;
            try out.append(b.arena, copy);
        }
    }

    fn mergeLookups(out: *std.ArrayList(Lookup), start: usize) void {
        const items = out.items[start..];
        if (items.len < 2) return;
        std.mem.sort(Lookup, items, {}, struct {
            fn less(_: void, a: Lookup, c: Lookup) bool {
                return a.index < c.index;
            }
        }.less);
        var j: usize = 0;
        for (items[1..]) |l| {
            if (l.index != items[j].index) {
                j += 1;
                items[j] = l;
                continue;
            }
            items[j].mask |= l.mask;
            items[j].joins_non_joiner = items[j].joins_non_joiner and l.joins_non_joiner;
            items[j].joins_joiner = items[j].joins_joiner and l.joins_joiner;
        }
        out.shrinkRetainingCapacity(start + j + 1);
    }
};

pub const Request = struct {
    script: Script,
    right_to_left: bool,
    language: []const u8 = "",
    features: []const Wanted = &.{},
    legacy_kerning: bool = false,
};

fn chooseScript(side: *const Tables.Side, script: Script, chosen: *u32, found: *bool) ?Table {
    var tags: [3]u32 = @splat(0);
    if (script.newTag()) |tag| {
        tags[0] = if (script == .mymr) 0 else tag + 1;
        tags[1] = tag;
    }
    tags[2] = script.tag();
    for (tags) |tag| if (tag != 0) if (side.script(tag)) |t| {
        chosen.* = tag;
        found.* = true;
        return t;
    };
    found.* = false;
    inline for (.{ "DFLT", "dflt", "latn" }) |name| if (side.script(comptime tagOf(name))) |t| {
        chosen.* = comptime tagOf(name);
        return t;
    };
    chosen.* = 0;
    return null;
}

fn chooseLanguage(side: *const Tables.Side, script: ?Table, tags: []const u32) Table {
    for (tags) |tag| {
        const t = side.language(script, tag);
        if (side.hasLanguage(script, tag)) return t;
    }
    return side.language(script, comptime tagOf("dflt"));
}

pub fn init(arena: Allocator, tables: *Tables, request: Request) Allocator.Error!Plan {
    var chosen: [2]u32 = undefined;
    var found: [2]bool = undefined;
    var languages_of: [2]Table = undefined;
    const tags = languages.tagsOf(request.language);
    for (&tables.sides, 0..) |*side, i| {
        const script = chooseScript(side, request.script, &chosen[i], &found[i]);
        languages_of[i] = chooseLanguage(side, script, tags.slice());
    }
    var b: Builder = .{ .arena = arena, .tables = tables, .script = request.script, .languages = languages_of };
    const shaper: Shaper = .of(request.script, chosen[0]);
    try collect(&b, shaper, request);
    return compile(&b, shaper, request, chosen, found);
}

fn collect(b: *Builder, shaper: Shaper, request: Request) Allocator.Error!void {
    try b.enable(comptime tagOf("rvrn"), .{});
    try b.pause(.none);
    if (request.right_to_left) {
        try b.enable(comptime tagOf("rtla"), .{});
        try b.masked(comptime tagOf("rtlm"), .{});
    } else {
        try b.enable(comptime tagOf("ltra"), .{});
        try b.enable(comptime tagOf("ltrm"), .{});
    }
    inline for (.{ "frac", "numr", "dnom" }) |t| try b.masked(comptime tagOf(t), .{});
    try b.add(comptime tagOf("rand"), .{ .global = true, .random = true }, 255);
    switch (shaper) {
        .arabic => try @import("arabic.zig").collect(b),
        .hangul => try @import("hangul.zig").collect(b),
        .indic => try @import("indic.zig").collect(b),
        .khmer => try @import("khmer.zig").collect(b),
        .myanmar => try @import("myanmar.zig").collect(b),
        .universal => try @import("universal.zig").collect(b),
        .plain, .hebrew, .thai => {},
    }
    inline for (.{ "abvm", "blwm", "ccmp", "locl", "rlig" }) |t| try b.enable(comptime tagOf(t), .{});
    inline for (.{ "mark", "mkmk" }) |t| try b.enable(comptime tagOf(t), .{ .manual_non_joiner = true, .manual_joiner = true });
    inline for (.{ "calt", "clig", "curs", "dist", "liga", "rclt" }) |t| try b.enable(comptime tagOf(t), .{});
    try b.enable(comptime tagOf("kern"), .{ .fallback = true });
    for (request.features) |f| try b.add(f.tag, .{ .global = true }, f.value);
    switch (shaper) {
        .hangul => try b.masked(comptime tagOf("calt"), .{}),
        .indic => try b.disable(comptime tagOf("liga")),
        .khmer => {
            try b.enable(comptime tagOf("clig"), .{});
            try b.disable(comptime tagOf("liga"));
        },
        else => {},
    }
}

fn compile(b: *Builder, shaper: Shaper, request: Request, chosen: [2]u32, found: [2]bool) Allocator.Error!Plan {
    b.merge();
    var required: [2]u16 = undefined;
    var required_stage: [2]u16 = @splat(0);
    for (&b.tables.sides, b.languages, &required) |*side, language, *r| r.* = side.required(language);
    var features: std.ArrayList(Feature) = .empty;
    var global: u32 = global_bit;
    var next_bit: u32 = 1;
    for (b.items.items) |item| {
        const uses_global = item.flags.global and item.max == 1;
        const bits: u32 = if (uses_global) 0 else @min(8, 32 - @clz(item.max));
        if (item.max == 0 or next_bit + bits >= global_shift) continue;
        var f: Feature = .{ .tag = item.tag, .index = undefined, .stage = item.stage, .shift = global_shift, .mask = global_bit, .flags = item.flags, .needs_fallback = false };
        for (&b.tables.sides, 0..) |*side, i| {
            if (required[i] != Tables.none and side.featureTag(required[i]) == item.tag) required_stage[i] = item.stage[i];
            f.index[i] = side.feature(b.languages[i], item.tag);
        }
        f.needs_fallback = f.index[0] == Tables.none and f.index[1] == Tables.none;
        if (f.needs_fallback and !item.flags.fallback) continue;
        if (!uses_global) {
            f.shift = @intCast(next_bit);
            f.mask = (@as(u32, 1) << @intCast(next_bit + bits)) - (@as(u32, 1) << @intCast(next_bit));
            next_bit += bits;
            global |= item.default << f.shift & f.mask;
        }
        try features.append(b.arena, f);
    }
    try b.pauseSide(0, .none);
    try b.pauseSide(1, .none);
    var p: Plan = .{
        .script = request.script,
        .right_to_left = request.right_to_left,
        .shaper = shaper,
        .features = features.items,
        .lookups = undefined,
        .stages = undefined,
        .chosen = chosen,
        .found = found,
        .global_mask = global,
        .own = .{},
        .marks_in_table = false,
        .uses_positions = false,
        .uses_kern_table = false,
        .falls_back_for_marks = false,
    };
    for (0..2) |side| {
        var lookups: std.ArrayList(Lookup) = .empty;
        const stages = try b.arena.alloc(Stage, b.pauses[side].items.len);
        for (stages, b.pauses[side].items, 0..) |*stage, pause, n| {
            const start = lookups.items.len;
            if (required_stage[side] == n) try b.addLookups(&lookups, side, required[side], .{ .index = 0, .mask = global_bit });
            for (features.items) |f| if (f.stage[side] == n) try b.addLookups(&lookups, side, f.index[side], .{
                .index = 0,
                .mask = f.mask,
                .joins_non_joiner = !f.flags.manual_non_joiner,
                .joins_joiner = !f.flags.manual_joiner,
                .random = f.flags.random,
                .per_syllable = f.flags.per_syllable,
            });
            Builder.mergeLookups(&lookups, start);
            stage.* = .{ .end = lookups.items.len, .pause = pause };
        }
        p.lookups[side] = lookups.items;
        p.stages[side] = stages;
    }
    p.choosePositioning(b.tables, request.legacy_kerning);
    p.fillOwn();
    return p;
}

fn choosePositioning(p: *Plan, tables: *const Tables, legacy_kerning: bool) void {
    const kern = p.find(comptime tagOf("kern"));
    p.own.kerning = if (kern) |k| k.mask else 0;
    const has_kern = if (kern) |k| k.index[1] != Tables.none else false;
    p.uses_positions = tables.sides[1].exists() and !(p.shaper == .hebrew and p.chosen[1] != comptime tagOf("hebr"));
    p.uses_kern_table = legacy_kerning and p.shaper.fallsBack() and !(has_kern and p.uses_positions);
    p.marks_in_table = p.maskOf("mark") != 0;
    p.falls_back_for_marks = !p.uses_positions and p.shaper.fallsBack();
}

fn fillOwn(p: *Plan) void {
    p.own.fraction = p.maskOf("frac");
    p.own.numerator = p.maskOf("numr");
    p.own.denominator = p.maskOf("dnom");
    p.own.mirrored = p.maskOf("rtlm");
    const tags: []const u32 = switch (p.shaper) {
        .arabic => &@import("arabic.zig").tags,
        .hangul => &@import("hangul.zig").tags,
        .indic => &@import("indic.zig").tags,
        .khmer => &@import("khmer.zig").tags,
        .universal => &@import("universal.zig").tags,
        else => &.{},
    };
    p.own.needs_fallback = p.shaper == .arabic and p.script == .arab;
    for (tags, p.own.masks[0..tags.len]) |tag, *mask| {
        const f = p.find(tag);
        mask.* = if (f) |x| (@as(u32, 1) << x.shift) & x.mask else 0;
        if (p.shaper == .arabic and !@import("arabic.zig").isSyriac(tag)) p.own.needs_fallback = p.own.needs_fallback and f != null and f.?.needs_fallback;
    }
    p.own.is_old = p.shaper == .indic and p.chosen[0] & 0xFF != '2';
}

pub fn find(p: *const Plan, tag: u32) ?*const Feature {
    for (p.features) |*f| if (f.tag == tag) return f;
    return null;
}

pub fn maskOf(p: *const Plan, comptime name: *const [4]u8) u32 {
    const f = p.find(comptime tagOf(name)) orelse return 0;
    return (@as(u32, 1) << f.shift) & f.mask;
}
