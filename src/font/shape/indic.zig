//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Plan = @import("Plan.zig");
const Shaper = @import("Shaper.zig");
const syllables = @import("syllables.zig");
const Info = Buffer.Info;
const Run = Shaper.Run;
const Error = Buffer.Error;
const tagOf = unicode.tagOf;

pub const category = struct {
    pub const consonant = 1;
    pub const vowel = 2;
    pub const nukta = 3;
    pub const halant = 4;
    pub const non_joiner = 5;
    pub const joiner = 6;
    pub const matra = 7;
    pub const modifier = 8;
    pub const placeholder = 10;
    pub const circle = 11;
    pub const register = 12;
    pub const matra_post = 13;
    pub const repha = 14;
    pub const ra = 15;
    pub const medial = 16;
    pub const stacker = 18;
};

pub const place = struct {
    pub const start = 0;
    pub const reph = 1;
    pub const pre_matra = 2;
    pub const pre_consonant = 3;
    pub const base = 4;
    pub const after_main = 5;
    pub const before_sub = 7;
    pub const below = 8;
    pub const after_sub = 9;
    pub const before_post = 10;
    pub const post = 11;
    pub const after_post = 12;
    pub const modifier = 13;
    pub const end = 14;
};

pub const tags = [_]u32{ tagOf("rphf"), tagOf("pref"), tagOf("blwf"), tagOf("abvf"), tagOf("half"), tagOf("pstf"), tagOf("init") };
const rphf = 0;
const pref = 1;
const blwf = 2;
const abvf = 3;
const half = 4;
const pstf = 5;
const init = 6;

const broken = 4;

pub fn collect(b: *Plan.Builder) Error!void {
    const local: Plan.Flags = .{ .manual_non_joiner = true, .manual_joiner = true, .per_syllable = true };
    var all = local;
    all.global = true;
    try b.pause(.indic_syllables);
    try b.enable(comptime tagOf("locl"), .{ .per_syllable = true });
    try b.enable(comptime tagOf("ccmp"), .{ .per_syllable = true });
    try b.pause(.indic_first);
    inline for (.{ "nukt", "akhn", "rphf", "rkrf", "pref", "blwf", "abvf", "half", "pstf", "vatu", "cjct" }) |name| {
        const tag = comptime tagOf(name);
        try b.masked(tag, if (std.mem.indexOfScalar(u32, &tags, tag) != null) local else all);
        try b.pause(.none);
    }
    try b.pause(.indic_last);
    try b.masked(comptime tagOf("init"), local);
    inline for (.{ "pres", "abvs", "blws", "psts", "haln" }) |name| try b.masked(comptime tagOf(name), all);
}

const Repha = enum { implicit, explicit, encoded };

const Config = struct { virama: u32, reph_place: u8 = place.before_post, reph: Repha = .implicit, below_first: bool = true };

fn configOf(script: unicode.Script) Config {
    return switch (script) {
        .deva => .{ .virama = 0x94D },
        .beng => .{ .virama = 0x9CD, .reph_place = place.after_sub },
        .guru => .{ .virama = 0xA4D, .reph_place = place.before_sub },
        .gujr => .{ .virama = 0xACD },
        .orya => .{ .virama = 0xB4D, .reph_place = place.after_main },
        .taml => .{ .virama = 0xBCD, .reph_place = place.after_post },
        .telu => .{ .virama = 0xC4D, .reph_place = place.after_post, .reph = .explicit, .below_first = false },
        .knda => .{ .virama = 0xCCD, .reph_place = place.after_post, .below_first = false },
        .mlym => .{ .virama = 0xD4D, .reph_place = place.after_main, .reph = .encoded },
        else => .{ .virama = 0 },
    };
}

fn isOneOf(i: *const Info, comptime wanted: []const u8) bool {
    if (i.props & Buffer.ligated != 0) return false;
    return std.mem.indexOfScalar(u8, wanted, i.category) != null;
}

fn isConsonant(i: *const Info) bool {
    return isOneOf(i, &.{ category.consonant, category.stacker, category.ra, category.medial, category.vowel, category.placeholder, category.circle });
}

fn isJoiner(i: *const Info) bool {
    return isOneOf(i, &.{ category.joiner, category.non_joiner });
}

fn isHalant(i: *const Info) bool {
    return isOneOf(i, &.{category.halant});
}

fn isMatra(i: *const Info) bool {
    return i.category == category.matra or i.category == category.matra_post;
}

pub fn categorize(b: *Buffer) void {
    for (b.info.items) |*i| {
        const c = unicode.indic(i.code);
        i.category = c[0];
        i.place = c[1];
    }
}

pub fn findSyllables(b: *Buffer) void {
    syllables.find(b, .indic, broken);
}

const State = struct { r: *Run, config: Config, no_context: bool };

fn would(s: *const State, comptime name: *const [4]u8, glyphs: []const u32) Error!bool {
    return s.r.wouldSubstitute(comptime tagOf(name), glyphs, s.no_context);
}

fn placeOf(s: *const State, consonant: u32, virama: u32) Error!u8 {
    const before = [2]u32{ virama, consonant };
    const after = [2]u32{ consonant, virama };
    if (try would(s, "blwf", &before) or try would(s, "blwf", &after) or try would(s, "vatu", &before) or try would(s, "vatu", &after)) return place.below;
    if (try would(s, "pstf", &before) or try would(s, "pstf", &after) or try would(s, "pref", &before) or try would(s, "pref", &after)) return place.post;
    return place.base;
}

pub fn reorderFirst(r: *Run) Error!bool {
    const b = r.b;
    const s: State = .{ .r = r, .config = configOf(b.script), .no_context = !r.plan.own.is_old and b.script != .mlym };
    if (r.font.glyph(s.config.virama)) |virama| {
        var known: ?[2]u32 = null;
        for (b.info.items) |*i| {
            if (i.place != place.base) continue;
            if (known == null or known.?[0] != i.code) known = .{ i.code, try placeOf(&s, i.code, virama) };
            i.place = @intCast(known.?[1]);
            b.spend(8);
        }
    }
    const inserted = try syllables.insertCircles(r, broken, category.circle, category.repha, place.end);
    var it: Buffer.Syllables = .{ .buffer = b };
    while (it.next()) |syllable| {
        const start, const end = syllable;
        if (b.info.items[start].syllable & 15 != 3 and b.info.items[start].syllable & 15 < 5) try reorderSyllable(&s, start, end);
    }
    return inserted;
}

const Base = struct { at: usize, has_reph: bool };

fn findBase(s: *const State, start: usize, end: usize) Error!Base {
    const info = s.r.b.info.items;
    var base: Base = .{ .at = end, .has_reph = false };
    var limit = start;
    const explicit = s.config.reph == .explicit;
    const may_form = s.r.plan.own.masks[rphf] != 0 and start + 3 <= end and switch (s.config.reph) {
        .implicit => !isJoiner(&info[start + 2]),
        .explicit => info[start + 2].category == category.joiner,
        .encoded => false,
    };
    if (may_form) {
        const glyphs = [3]u32{ info[start].code, info[start + 1].code, info[start + 2].code };
        base.has_reph = try would(s, "rphf", glyphs[0..2]) or (explicit and try would(s, "rphf", &glyphs));
        if (base.has_reph) limit += 2;
    } else if (s.config.reph == .encoded and info[start].category == category.repha) {
        base.has_reph = true;
        limit += 1;
    }
    if (base.has_reph) {
        while (limit < end and isJoiner(&info[limit])) limit += 1;
        base.at = start;
    }
    var i = end;
    var seen_below = false;
    while (true) {
        i -= 1;
        if (isConsonant(&info[i])) {
            base.at = i;
            if (info[i].place != place.below and (info[i].place != place.post or seen_below)) break;
            if (info[i].place == place.below) seen_below = true;
        } else if (start < i and info[i].category == category.joiner and info[i - 1].category == category.halant) break;
        if (i <= limit) break;
    }
    if (base.has_reph and base.at == start and limit - base.at <= 2) base.has_reph = false;
    return base;
}

fn moveOldHalant(s: *const State, base: usize, end: usize) void {
    const info = s.r.b.info.items;
    const once = s.r.b.script == .knda;
    for (base + 1..end) |i| {
        if (info[i].category != category.halant) continue;
        var j = end - 1;
        while (j > i) : (j -= 1) if (isConsonant(&info[j]) or (once and info[j].category == category.halant)) break;
        if (info[j].category != category.halant and j > i) std.mem.rotate(Info, info[i .. j + 1], 1);
        break;
    }
}

fn attachMarks(info: []Info) void {
    var last: u8 = place.start;
    for (info, 0..) |*this, i| {
        switch (this.category) {
            category.joiner, category.non_joiner, category.nukta, category.register, category.medial, category.halant => {
                this.place = last;
                if (this.category != category.halant or last != place.pre_matra) continue;
                var j = i;
                while (j > 0) : (j -= 1) if (info[j - 1].place != place.pre_matra) {
                    this.place = info[j - 1].place;
                    break;
                };
            },
            else => {
                if (this.place == place.modifier) continue;
                if (this.category == category.matra_post and i > 0 and info[i - 1].category == category.modifier) info[i - 1].place = this.place;
                last = this.place;
            },
        }
    }
}

fn ownBefore(info: []Info, base: usize) void {
    var last = base;
    if (base >= info.len) return;
    for (base + 1..info.len) |i| {
        if (isConsonant(&info[i])) {
            for (info[last + 1 .. i]) |*j| if (j.place < place.modifier) {
                j.place = info[i].place;
            };
            last = i;
        } else if (isMatra(&info[i])) last = i;
    }
}

fn earlier(_: void, a: Info, b: Info) bool {
    return a.place < b.place;
}

pub fn flipMatras(info: []Info, first: usize, last: usize, comptime isLeft: fn (*const Info) bool) void {
    std.mem.reverse(Info, info[first .. last + 1]);
    var i = first;
    for (first..last + 1) |j| if (isLeft(&info[j])) {
        std.mem.reverse(Info, info[i .. j + 1]);
        i = j + 1;
    };
}

fn sortSyllable(s: *const State, start: usize, end: usize) usize {
    const b = s.r.b;
    const info = b.info.items;
    const syllable = info[start].syllable;
    for (info[start..end], 0..) |*i, n| i.syllable = @truncate(n);
    std.mem.sort(Info, info[start..end], {}, earlier);
    var base = end;
    var first: ?usize = null;
    var last: usize = 0;
    for (start..end) |i| {
        if (info[i].place == place.base) {
            base = i;
            break;
        }
        if (info[i].place != place.pre_matra) continue;
        if (first == null) first = i;
        last = i;
    }
    if (first) |f| if (f < last) flipMatras(info, f, last, isMatra);
    if (s.r.plan.own.is_old or end - start > 127) {
        b.mergeClusters(base, end);
    } else for (base..end) |i| {
        if (info[i].syllable == 255) continue;
        var low = i;
        var high = i;
        var j = start + info[i].syllable;
        while (j != i) {
            low = @min(low, j);
            high = @max(high, j);
            const next = start + info[j].syllable;
            info[j].syllable = 255;
            j = next;
        }
        b.mergeClusters(@max(base, low), high + 1);
    }
    for (info[start..end]) |*i| i.syllable = syllable;
    return base;
}

fn reorderSyllable(s: *const State, start: usize, end: usize) Error!void {
    const b = s.r.b;
    const info = b.info.items;
    if (b.script == .knda and start + 3 <= end and isOneOf(&info[start], &.{category.ra}) and isOneOf(&info[start + 1], &.{category.halant}) and isOneOf(&info[start + 2], &.{category.joiner})) {
        b.mergeClusters(start + 1, start + 3);
        std.mem.swap(Info, &info[start + 1], &info[start + 2]);
    }
    const found = try findBase(s, start, end);
    for (info[start..found.at]) |*i| i.place = @min(place.pre_consonant, i.place);
    if (found.at < end) info[found.at].place = place.base;
    if (found.has_reph) info[start].place = place.reph;
    if (s.r.plan.own.is_old and found.at < end) moveOldHalant(s, found.at, end);
    attachMarks(info[start..end]);
    ownBefore(info[start..end], found.at - start);
    const base = sortSyllable(s, start, end);
    try setMasks(s, start, base, end);
}

fn setMasks(s: *const State, start: usize, base: usize, end: usize) Error!void {
    const info = s.r.b.info.items;
    const own = &s.r.plan.own;
    for (info[start..end]) |*i| {
        if (i.place != place.reph) break;
        i.mask |= own.masks[rphf];
    }
    var before = own.masks[half];
    if (!own.is_old and s.config.below_first) before |= own.masks[blwf];
    for (info[start..base]) |*i| i.mask |= before;
    if (base < end) for (info[base + 1 .. end]) |*i| {
        i.mask |= own.masks[blwf] | own.masks[abvf] | own.masks[pstf];
    };
    if (own.is_old and s.r.b.script == .deva) for (start..base) |i| {
        if (i + 1 >= base or info[i].category != category.ra or info[i + 1].category != category.halant) continue;
        if (i + 2 != base and info[i + 2].category == category.joiner) continue;
        info[i].mask |= own.masks[blwf];
        info[i + 1].mask |= own.masks[blwf];
    };
    if (own.masks[pref] != 0 and base + 2 < end) for (base + 1..end - 1) |i| {
        if (!try would(s, "pref", &.{ info[i].code, info[i + 1].code })) continue;
        info[i].mask |= own.masks[pref];
        info[i + 1].mask |= own.masks[pref];
        break;
    };
    for (start + 1..end) |i| {
        if (!isJoiner(&info[i])) continue;
        const stops_half = info[i].category == category.non_joiner;
        var j = i;
        while (true) {
            j -= 1;
            if (stops_half) info[j].mask &= ~own.masks[half];
            if (j <= start or isConsonant(&info[j])) break;
        }
    }
}

pub fn reorderLast(r: *Run) void {
    const b = r.b;
    const virama = r.font.glyph(configOf(b.script).virama) orelse 0;
    var it: Buffer.Syllables = .{ .buffer = b };
    while (it.next()) |syllable| {
        const start, const end = syllable;
        finishSyllable(r, start, end, virama);
    }
}

fn finishSyllable(r: *Run, start: usize, end: usize, virama: u32) void {
    const b = r.b;
    const info = b.info.items;
    if (virama != 0) for (info[start..end]) |*i| {
        if (i.code != virama or i.props & Buffer.ligated == 0 or i.props & Buffer.multiplied == 0) continue;
        i.category = category.halant;
        i.props &= ~@as(u16, Buffer.ligated | Buffer.multiplied);
    };
    var tries_pref = r.plan.own.masks[pref] != 0;
    var base = baseAgain(r, start, end, &tries_pref);
    if (start + 1 < end and start < base) moveMatras(b, start, &base, end);
    if (start + 1 < end and info[start].place == place.reph and (info[start].category == category.repha) != info[start].isLigatedOnly()) moveReph(b, start, &base, end);
    if (tries_pref and base + 1 < end) movePref(r, start, base, end);
    if (info[start].place != place.pre_matra) return;
    const follows = start > 0 and switch (info[start - 1].character.category) {
        .Cf, .Cn, .Co, .Cs, .Ll, .Lm, .Lo, .Lt, .Lu, .Mc, .Me, .Mn => true,
        else => false,
    };
    if (!follows) info[start].mask |= r.plan.own.masks[init];
}

fn baseAgain(r: *Run, start: usize, end: usize, tries_pref: *bool) usize {
    const b = r.b;
    const info = b.info.items;
    const mask = r.plan.own.masks[pref];
    var base = start;
    while (base < end and info[base].place < place.base) base += 1;
    if (base < end) found: {
        if (tries_pref.* and base + 1 < end) for (base + 1..end) |i| {
            if (info[i].mask & mask == 0) continue;
            if (info[i].props & Buffer.substituted == 0 or !info[i].isLigatedOnly()) {
                base = i;
                while (base < end and isHalant(&info[base])) base += 1;
                if (base < end) info[base].place = place.base;
                tries_pref.* = false;
            }
            break;
        };
        if (base == end) break :found;
        if (b.script == .mlym) skipBelow(info[0..end], &base);
        if (start < base and info[base].place > place.base) base -= 1;
    }
    if (base == end and start < base and isOneOf(&info[base - 1], &.{category.joiner})) base -= 1;
    if (base < end) while (start < base and isOneOf(&info[base], &.{ category.nukta, category.halant })) {
        base -= 1;
    };
    return base;
}

fn skipBelow(info: []Info, base: *usize) void {
    var i = base.* + 1;
    while (i < info.len) : (i += 1) {
        while (i < info.len and isJoiner(&info[i])) i += 1;
        if (i == info.len or !isHalant(&info[i])) break;
        i += 1;
        while (i < info.len and isJoiner(&info[i])) i += 1;
        if (i < info.len and isConsonant(&info[i]) and info[i].place == place.below) {
            base.* = i;
            info[i].place = place.base;
        }
    }
}

fn hasNoHalf(script: unicode.Script) bool {
    return script == .mlym or script == .taml;
}

fn moveMatras(b: *Buffer, start: usize, base: *usize, end: usize) void {
    const info = b.info.items;
    var to = if (base.* == end) base.* -| 2 else base.* - 1;
    to = @max(to, start);
    if (!hasNoHalf(b.script)) while (true) {
        while (to > start and !isOneOf(&info[to], &.{ category.matra, category.matra_post, category.halant })) to -= 1;
        if (!isHalant(&info[to]) or info[to].place == place.pre_matra) {
            to = start;
            break;
        }
        if (to + 1 >= end or info[to + 1].category != category.joiner or to == start) break;
        to -= 1;
    };
    if (start < to and info[to].place != place.pre_matra) {
        var i = to;
        while (i > start) : (i -= 1) {
            if (info[i - 1].place != place.pre_matra) continue;
            const from = i - 1;
            if (from < base.* and base.* <= to) base.* -= 1;
            std.mem.rotate(Info, info[from .. to + 1], 1);
            b.mergeClusters(to, @min(end, base.* + 1));
            to -= 1;
        }
        return;
    }
    for (start..base.*) |i| if (info[i].place == place.pre_matra) {
        b.mergeClusters(i, @min(end, base.* + 1));
        break;
    };
}

fn afterHalant(info: []const Info, start: usize, base: usize) ?usize {
    var at = start + 1;
    while (at < base and !isHalant(&info[at])) at += 1;
    if (at >= base) return null;
    return if (at + 1 < base and isJoiner(&info[at + 1])) at + 1 else at;
}

fn rephTarget(b: *Buffer, start: usize, base: usize, end: usize) usize {
    const info = b.info.items;
    const wanted = configOf(b.script).reph_place;
    if (afterHalant(info, start, base)) |at| return at;
    if (wanted == place.after_main and base < end) {
        var at = base;
        while (at + 1 < end and info[at + 1].place <= place.after_main) at += 1;
        return at;
    }
    if (wanted == place.after_sub and base < end) {
        var at = base;
        while (at + 1 < end) : (at += 1) switch (info[at + 1].place) {
            place.post, place.after_post, place.modifier => break,
            else => {},
        };
        return at;
    }
    var at = end - 1;
    while (at > start and info[at].place == place.modifier) at -= 1;
    if (isHalant(&info[at])) {
        var i = base + 1;
        while (i < at) : (i += 1) if (isMatra(&info[i])) {
            at -= 1;
        };
    }
    return at;
}

fn moveReph(b: *Buffer, start: usize, base: *usize, end: usize) void {
    const to = rephTarget(b, start, base.*, end);
    b.mergeClusters(start, to + 1);
    std.mem.rotate(Info, b.info.items[start .. to + 1], 1);
    if (start < base.* and base.* <= to) base.* -= 1;
}

fn movePref(r: *Run, start: usize, base: usize, end: usize) void {
    const b = r.b;
    const info = b.info.items;
    for (base + 1..end) |from| {
        if (info[from].mask & r.plan.own.masks[pref] == 0) continue;
        if (!info[from].isLigatedOnly()) break;
        var to = base;
        if (!hasNoHalf(b.script)) while (to > start and !isOneOf(&info[to - 1], &.{ category.matra, category.matra_post, category.halant })) {
            to -= 1;
        };
        if (to > start and isHalant(&info[to - 1]) and to < end and isJoiner(&info[to])) to += 1;
        b.mergeClusters(to, from + 1);
        std.mem.rotate(Info, info[to .. from + 1], from - to);
        break;
    }
}
