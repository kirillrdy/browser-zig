//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Table = @import("../TrueType.zig").Table;
const Buffer = @import("Buffer.zig");
const Tables = @import("Tables.zig");
const Plan = @import("Plan.zig");
const Info = Buffer.Info;
const Lookup = Tables.Lookup;
const coverage = Tables.coverage;
const child = Tables.child;
const classOf = Tables.classOf;

const Applier = @This();

tables: *Tables,
b: *Buffer,
positioning: bool,
mask: u32 = 1,
flags: u32 = 0,
joins_non_joiner: bool = true,
joins_joiner: bool = true,
per_syllable: bool = false,
random: bool = false,
nesting: u8 = 0,
last_base: ?usize = null,
base_until: usize = 0,
digest: Tables.Digest = .{},
places: [most]usize = undefined,

const most = 64;
const Error = Buffer.Error;

pub fn refresh(a: *Applier) void {
    a.digest = .{};
    for (a.b.info.items) |i| a.digest.add(i.code);
}

pub fn run(a: *Applier, l: *const Plan.Lookup) Error!void {
    const lookup = try a.lookupAt(l.index) orelse return;
    if (!lookup.digest.mayMeet(&a.digest)) return;
    a.mask = l.mask;
    a.joins_non_joiner = l.joins_non_joiner;
    a.joins_joiner = l.joins_joiner;
    a.per_syllable = l.per_syllable;
    a.random = l.random;
    a.last_base = null;
    a.base_until = 0;
    try a.runLookup(lookup);
}

fn lookupAt(a: *Applier, index: usize) Error!?*const Lookup {
    return a.tables.sides[@intFromBool(a.positioning)].lookup(a.tables.arena, index, a.positioning);
}

fn runLookup(a: *Applier, lookup: *const Lookup) Error!void {
    const b = a.b;
    if (b.len() == 0 or a.mask == 0 or b.failed) return;
    a.flags = a.tables.cleanFlags(lookup.flags);
    if (!a.positioning and lookup.kind == 8) return a.backward(lookup);
    if (!a.positioning) b.clearOutput();
    b.at = 0;
    try a.forward(lookup);
    if (!a.positioning) try b.sync();
}

fn takes(a: *Applier, lookup: *const Lookup, info: *const Info) bool {
    return lookup.digest.mayHave(info.code) and info.mask & a.mask != 0 and a.hasProperty(info, a.flags);
}

fn forward(a: *Applier, lookup: *const Lookup) Error!void {
    const b = a.b;
    while (!b.failed) {
        const info = b.info.items;
        var j = b.at;
        while (j < info.len and !a.takes(lookup, &info[j])) j += 1;
        if (j > b.at) try b.nextMany(j - b.at);
        if (b.at >= b.len()) break;
        if (!try a.apply(lookup)) try b.next();
    }
}

fn backward(a: *Applier, lookup: *const Lookup) Error!void {
    const b = a.b;
    var i = b.len();
    while (i > 0 and !b.failed) {
        i -= 1;
        b.at = i;
        if (a.takes(lookup, b.cur())) _ = try a.apply(lookup);
    }
    b.at = 0;
}

fn apply(a: *Applier, lookup: *const Lookup) Error!bool {
    const code = a.b.cur().code;
    for (lookup.parts) |*part| {
        a.b.spend(1);
        if (a.b.failed) return false;
        if (!part.digest.mayHave(code)) continue;
        if (try a.applyPart(part)) return true;
    }
    return false;
}

fn applyPart(a: *Applier, part: *const Lookup.Part) Error!bool {
    const t = part.table;
    if (a.positioning) return switch (part.kind) {
        1 => a.adjust(t),
        2 => if (part.format == 1) a.pairs(t) else if (part.format == 2) a.pairClasses(t) else false,
        3 => part.format == 1 and a.cursive(t),
        4 => part.format == 1 and a.markToBase(t, false),
        5 => part.format == 1 and a.markToBase(t, true),
        6 => part.format == 1 and a.markToMark(t),
        7 => a.context(t),
        8 => a.chain(t),
        else => false,
    };
    return switch (part.kind) {
        1 => a.single(t),
        2 => part.format == 1 and try a.multiple(t),
        3 => part.format == 1 and try a.alternate(t),
        4 => part.format == 1 and try a.ligatures(t),
        5 => a.context(t),
        6 => a.chain(t),
        8 => part.format == 1 and a.reverseChain(t),
        else => false,
    };
}

fn recurse(a: *Applier, index: usize) Error!bool {
    if (a.nesting == 64) {
        a.b.failed = true;
        return false;
    }
    a.b.spend(1);
    if (a.b.failed or a.b.at >= a.b.len()) return false;
    const lookup = try a.lookupAt(index) orelse return false;
    const flags = a.flags;
    a.flags = a.tables.cleanFlags(lookup.flags);
    a.nesting += 1;
    defer {
        a.nesting -= 1;
        a.flags = flags;
    }
    return a.apply(lookup);
}

fn hasProperty(a: *const Applier, info: *const Info, flags: u32) bool {
    if (info.props & flags & Tables.ignored != 0) return false;
    if (info.props & Buffer.mark == 0) return true;
    if (flags & Tables.mark_filtering != 0) return a.tables.inMarkSet(flags >> 16, info.code);
    if (flags & Tables.attachment != 0) return flags & Tables.attachment == info.props & Tables.attachment;
    return true;
}

const Matcher = union(enum) {
    any,
    always,
    glyph,
    class: Table,
    covered: Table,

    fn matches(m: Matcher, code: u32, value: u16) bool {
        return switch (m) {
            .any, .always => true,
            .glyph => code == value,
            .class => |t| classOf(t, code) == value,
            .covered => |t| value != 0 and coverage(t.from(value), code) != null,
        };
    }
};

const Skipper = struct {
    a: *Applier,
    at: usize,
    flags: u32,
    mask: u32,
    matcher: Matcher,
    values: Table,
    value: usize = 0,
    syllable: u8,
    ignores_non_joiner: bool,
    ignores_joiner: bool,

    const Skip = enum { no, maybe, yes };
    const Result = enum { match, stop, skip };

    fn init(a: *Applier, at: usize, is_context: bool, matcher: Matcher, values: Table) Skipper {
        return .{
            .a = a,
            .at = at,
            .flags = a.flags,
            .mask = if (is_context) std.math.maxInt(u32) else a.mask,
            .matcher = matcher,
            .values = values,
            .syllable = if (a.per_syllable and !a.positioning) a.b.cur().syllable else 0,
            .ignores_non_joiner = a.positioning or (is_context and a.joins_non_joiner),
            .ignores_joiner = is_context or a.joins_joiner,
        };
    }

    fn skips(s: *const Skipper, info: *const Info) Skip {
        if (!s.a.hasProperty(info, s.flags)) return .yes;
        if (info.isIgnorable() and
            (s.ignores_non_joiner or !info.isNonJoiner()) and
            (s.ignores_joiner or !info.isJoiner()) and
            (s.a.positioning or !info.character.hidden)) return .maybe;
        return .no;
    }

    fn check(s: *const Skipper, info: *const Info) Result {
        const skip = s.skips(info);
        if (skip == .yes) return .skip;
        const fits = info.mask & s.mask != 0 and (s.syllable == 0 or s.syllable == info.syllable);
        if (fits) {
            if (s.matcher == .any) {
                if (skip == .no) return .match;
            } else if (s.matcher.matches(info.code, s.values.u16At(s.value * 2))) return .match;
        }
        return if (skip == .no) .stop else .skip;
    }

    fn next(s: *Skipper) bool {
        const info = s.a.b.info.items;
        while (s.at + 1 < info.len) {
            s.at += 1;
            s.a.b.spend(1);
            switch (s.check(&info[s.at])) {
                .match => {
                    s.value += 1;
                    return true;
                },
                .stop => return false,
                .skip => {},
            }
        }
        return false;
    }

    fn prev(s: *Skipper) bool {
        const info = s.a.b.behind();
        while (s.at > 0) {
            s.at -= 1;
            s.a.b.spend(1);
            switch (s.check(&info[s.at])) {
                .match => {
                    s.value += 1;
                    return true;
                },
                .stop => return false,
                .skip => {},
            }
        }
        return false;
    }
};

const Match = struct { end: usize, components: usize };

fn matchInput(a: *Applier, count: usize, values: Table, matcher: Matcher) ?Match {
    const b = a.b;
    if (count == 0 or count > most) return null;
    const first = b.cur();
    a.places[0] = b.at;
    if (count == 1) return .{ .end = b.at + 1, .components = first.ligCount() };
    var skipper: Skipper = .init(a, b.at, false, matcher, values);
    var total: usize = 0;
    var may_skip_base: ?bool = null;
    for (1..count) |i| {
        if (!skipper.next()) return null;
        a.places[i] = skipper.at;
        const this = &b.info.items[skipper.at];
        if (first.ligId() != 0 and first.ligComponent() != 0) {
            if (first.ligId() != this.ligId() or first.ligComponent() != this.ligComponent()) {
                if (may_skip_base == null) may_skip_base = a.baseIsSkipped(&skipper, first.ligId());
                if (!may_skip_base.?) return null;
            }
        } else if (this.ligId() != 0 and this.ligComponent() != 0 and this.ligId() != first.ligId()) return null;
        total += this.ligCountInLigation();
    }
    return .{ .end = skipper.at + 1, .components = total + first.ligCount() };
}

fn baseIsSkipped(a: *Applier, skipper: *const Skipper, id: u8) bool {
    const out = a.b.out.items;
    var j = out.len;
    while (j > 0 and out[j - 1].ligId() == id) {
        j -= 1;
        a.b.spend(1);
        if (out[j].ligComponent() == 0) return skipper.skips(&out[j]) == .yes;
    }
    return false;
}

fn matchBack(a: *Applier, count: usize, values: Table, matcher: Matcher) bool {
    if (count == 0) return true;
    var skipper: Skipper = .init(a, a.b.backLength(), true, matcher, values);
    for (0..count) |_| if (!skipper.prev()) return false;
    return true;
}

fn matchAhead(a: *Applier, count: usize, values: Table, matcher: Matcher, from: usize) bool {
    if (count == 0) return true;
    var skipper: Skipper = .init(a, from - 1, true, matcher, values);
    for (0..count) |_| if (!skipper.next()) return false;
    return true;
}

fn applyRecords(a: *Applier, matched: usize, records: Table, record_count: usize, match_end: usize) Error!void {
    const b = a.b;
    var places: [most]usize = undefined;
    var count = matched;
    const behind = b.backLength();
    for (places[0..count], a.places[0..count]) |*to, from| to.* = from - b.at + behind;
    var end = match_end - b.at + behind;
    for (0..@min(record_count, records.bytes.len / 4)) |i| {
        if (b.failed) break;
        const at: usize = records.u16At(i * 4);
        if (at >= count) continue;
        const before = b.backLength() + b.len() - b.at;
        if (places[at] >= before) continue;
        try b.moveTo(places[at]);
        if (b.failed) break;
        if (!try a.recurse(records.u16At(i * 4 + 2))) continue;
        const after = b.backLength() + b.len() - b.at;
        if (after == before) continue;
        var delta: isize = @as(isize, @intCast(after)) - @as(isize, @intCast(before));
        const place: isize = @intCast(places[at]);
        var new_end = @as(isize, @intCast(end)) + delta;
        if (new_end < place) {
            delta += place - new_end;
            new_end = place;
        }
        end = @intCast(new_end);
        count = shift(&places, count, at, delta) orelse break;
    }
    try b.moveTo(end);
}

fn shift(places: *[most]usize, count: usize, at: usize, change: isize) ?usize {
    var delta = change;
    var from = at + 1;
    if (delta > 0) {
        if (@as(usize, @intCast(delta)) + count > most) return null;
    } else {
        delta = @max(delta, @as(isize, @intCast(from)) - @as(isize, @intCast(count)));
        from = @intCast(@as(isize, @intCast(from)) - delta);
    }
    const to: usize = @intCast(@as(isize, @intCast(from)) + delta);
    const kept = count - from;
    if (to > from) std.mem.copyBackwards(usize, places[to..][0..kept], places[from..][0..kept]) else std.mem.copyForwards(usize, places[to..][0..kept], places[from..][0..kept]);
    for (at + 1..to) |j| places[j] = places[j - 1] + 1;
    for (places[to..][0..kept]) |*p| p.* = @intCast(@max(0, @as(isize, @intCast(p.*)) + delta));
    return to + kept;
}

fn context(a: *Applier, t: Table) Error!bool {
    const code = a.b.cur().code;
    switch (t.u16At(0)) {
        1 => {
            const index = coverage(child(t, 2), code) orelse return false;
            if (index >= t.u16At(4)) return false;
            return a.rules(child(t, 6 + index * 2), .glyph);
        },
        2 => {
            if (coverage(child(t, 2), code) == null) return false;
            const classes = child(t, 4);
            const index = classOf(classes, code);
            if (index >= t.u16At(6)) return false;
            return a.rules(child(t, 8 + @as(usize, index) * 2), .{ .class = classes });
        },
        3 => {
            if (coverage(child(t, 6), code) == null) return false;
            const count: usize = t.u16At(2);
            return a.rule(count, t.from(8), t.u16At(4), t.from(6 + count * 2), .{ .covered = t });
        },
        else => return false,
    }
}

fn rules(a: *Applier, set: Table, matcher: Matcher) Error!bool {
    for (0..@min(set.u16At(0), set.bytes.len / 2)) |i| {
        a.b.spend(1);
        if (a.b.failed) return false;
        const r = child(set, 2 + i * 2);
        const count: usize = r.u16At(0);
        if (count == 0) continue;
        if (try a.rule(count, r.from(4), r.u16At(2), r.from(2 + count * 2), matcher)) return true;
    }
    return false;
}

fn rule(a: *Applier, count: usize, input: Table, record_count: usize, records: Table, matcher: Matcher) Error!bool {
    const match = a.matchInput(count, input, matcher) orelse return false;
    try a.applyRecords(count, records, record_count, match.end);
    return true;
}

fn chain(a: *Applier, t: Table) Error!bool {
    const code = a.b.cur().code;
    switch (t.u16At(0)) {
        1 => {
            const index = coverage(child(t, 2), code) orelse return false;
            if (index >= t.u16At(4)) return false;
            return a.chainRules(child(t, 6 + index * 2), @splat(.glyph));
        },
        2 => {
            if (coverage(child(t, 2), code) == null) return false;
            const input = child(t, 6);
            const index = classOf(input, code);
            if (index >= t.u16At(10)) return false;
            return a.chainRules(child(t, 12 + @as(usize, index) * 2), .{ .{ .class = child(t, 4) }, .{ .class = input }, .{ .class = child(t, 8) } });
        },
        3 => {
            const c: Chain = .{ .t = t.from(2), .skipped = 1 };
            if (c.inputCount() == 0 or coverage(child(t, c.inputStart() + 4), code) == null) return false;
            return a.chainRule(c, @splat(.{ .covered = t }));
        },
        else => return false,
    }
}

const Chain = struct {
    t: Table,
    skipped: usize = 0,

    fn inputStart(c: Chain) usize {
        return 2 + @as(usize, c.t.u16At(0)) * 2;
    }
    fn inputCount(c: Chain) usize {
        return c.t.u16At(c.inputStart());
    }
    fn aheadStart(c: Chain) usize {
        return c.inputStart() + 2 + (c.inputCount() + c.skipped - 1) * 2;
    }
};

fn chainRules(a: *Applier, set: Table, matchers: [3]Matcher) Error!bool {
    for (0..@min(set.u16At(0), set.bytes.len / 2)) |i| {
        a.b.spend(1);
        if (a.b.failed) return false;
        const c: Chain = .{ .t = child(set, 2 + i * 2) };
        if (c.inputCount() == 0) continue;
        if (try a.chainRule(c, matchers)) return true;
    }
    return false;
}

fn chainRule(a: *Applier, c: Chain, matchers: [3]Matcher) Error!bool {
    const count = c.inputCount();
    const ahead = c.aheadStart();
    const ahead_count: usize = c.t.u16At(ahead);
    const match = a.matchInput(count, c.t.from(c.inputStart() + 2 + c.skipped * 2), matchers[1]) orelse return false;
    if (!a.matchAhead(ahead_count, c.t.from(ahead + 2), matchers[2], match.end)) return false;
    if (!a.matchBack(c.t.u16At(0), c.t.from(2), matchers[0])) return false;
    const records = ahead + 2 + ahead_count * 2;
    try a.applyRecords(count, c.t.from(records + 2), c.t.u16At(records), match.end);
    return true;
}

fn setClass(a: *Applier, glyph: u32, guess: u16, change: enum { none, ligated, multiplied }) void {
    const info = a.b.cur();
    a.digest.add(glyph);
    var props = info.props | Buffer.substituted;
    switch (change) {
        .none => {},
        .ligated => props = (props | Buffer.ligated) & ~@as(u16, Buffer.multiplied),
        .multiplied => props |= Buffer.multiplied,
    }
    if (a.tables.hasClasses()) {
        info.props = props & Buffer.preserved | a.tables.propsOf(glyph);
    } else if (guess != 0) {
        info.props = props & Buffer.preserved | guess;
    } else info.props = props;
}

fn substitute(a: *Applier, glyph: u32) Error!bool {
    a.setClass(glyph, 0, .none);
    try a.b.replaceGlyph(glyph);
    return true;
}

fn single(a: *Applier, t: Table) Error!bool {
    const code = a.b.cur().code;
    const index = coverage(child(t, 2), code) orelse return false;
    switch (t.u16At(0)) {
        1 => return a.substitute((code + t.u16At(4)) & 0xFFFF),
        2 => {
            if (index >= t.u16At(4)) return false;
            return a.substitute(t.u16At(6 + index * 2));
        },
        else => return false,
    }
}

fn multiple(a: *Applier, t: Table) Error!bool {
    const b = a.b;
    const index = coverage(child(t, 2), b.cur().code) orelse return false;
    if (index >= t.u16At(4)) return false;
    const sequence = child(t, 6 + index * 2);
    const count: usize = @min(sequence.u16At(0), sequence.bytes.len / 2);
    if (count == 1) return a.substitute(sequence.u16At(2));
    if (count == 0) {
        b.deleteGlyph();
        return true;
    }
    const guess: u16 = if (b.cur().props & Buffer.ligature != 0) Buffer.base else 0;
    const id = b.cur().ligId();
    for (0..count) |i| {
        b.spend(1);
        if (b.failed) break;
        if (id == 0) b.cur().setComponent(0, i);
        const glyph = sequence.u16At(2 + i * 2);
        a.setClass(glyph, guess, .multiplied);
        var info = b.cur().*;
        info.code = glyph;
        try b.output(info);
    }
    b.at += 1;
    return true;
}

fn alternate(a: *Applier, t: Table) Error!bool {
    const b = a.b;
    const index = coverage(child(t, 2), b.cur().code) orelse return false;
    if (index >= t.u16At(4)) return false;
    const set = child(t, 6 + index * 2);
    const count: u32 = set.u16At(0);
    if (count == 0) return false;
    var choice = (a.mask & b.cur().mask) >> @intCast(@ctz(a.mask));
    if (choice == 255 and a.random) {
        b.random = b.random *% 48271 % 2147483647;
        choice = b.random % count + 1;
    }
    if (choice > count or choice == 0) return false;
    return a.substitute(set.u16At(choice * 2));
}

fn ligatures(a: *Applier, t: Table) Error!bool {
    const index = coverage(child(t, 2), a.b.cur().code) orelse return false;
    if (index >= t.u16At(4)) return false;
    const set = child(t, 6 + index * 2);
    const count = @min(set.u16At(0), set.bytes.len / 2);
    const second = a.plainSecond();
    for (0..count) |i| {
        a.b.spend(1);
        if (a.b.failed) return false;
        const l = child(set, 2 + i * 2);
        const size: usize = l.u16At(2);
        if (size == 0) continue;
        if (size == 1) return a.substitute(l.u16At(0));
        if (second) |code| if (l.u16At(4) != code) continue;
        const match = a.matchInput(size, l.from(4), .glyph) orelse continue;
        try a.ligate(size, match, l.u16At(0));
        return true;
    }
    return false;
}

pub fn begin(a: *Applier, mask: u32, flags: u32) void {
    a.mask = mask;
    a.flags = flags;
    a.joins_non_joiner = true;
    a.joins_joiner = true;
    a.per_syllable = false;
}

pub fn nextUnskipped(a: *Applier, at: usize) ?usize {
    a.b.at = at;
    var skipper: Skipper = .init(a, at, false, .any, .{});
    return if (skipper.next()) skipper.at else null;
}

pub fn ligateSimply(a: *Applier, count: usize, rest: Table, glyph: u32) Error!bool {
    if (a.b.cur().mask & a.mask == 0 or !a.hasProperty(a.b.cur(), a.flags)) return false;
    const match = a.matchInput(count, rest, .glyph) orelse return false;
    try a.ligate(count, match, glyph);
    return true;
}

fn plainSecond(a: *Applier) ?u32 {
    var skipper: Skipper = .init(a, a.b.at, true, .always, .{});
    if (!skipper.next()) return null;
    const info = &a.b.info.items[skipper.at];
    return if (skipper.skips(info) == .no) info.code else null;
}

fn ligate(a: *Applier, count: usize, match: Match, glyph: u32) Error!void {
    const b = a.b;
    b.mergeClusters(b.at, match.end);
    const first = b.info.items[a.places[0]].props;
    var all_marks = true;
    for (a.places[1..count]) |p| all_marks = all_marks and b.info.items[p].props & Buffer.mark != 0;
    const is_mark = all_marks and first & Buffer.mark != 0;
    const is_ligature = !is_mark and !(all_marks and first & Buffer.base != 0);
    const id: u8 = if (is_ligature) b.newLigature() else 0;
    var last_id = b.cur().ligId();
    var last: usize = b.cur().ligCount();
    var so_far = last;
    if (is_ligature) {
        b.cur().setLigature(id, match.components);
        if (b.cur().character.category == .Mn) b.cur().setCategory(.Lo);
    }
    a.setClass(glyph, if (is_ligature) Buffer.ligature else 0, .ligated);
    try b.replaceGlyph(glyph);
    for (a.places[1..count]) |place| {
        while (b.at < place) {
            if (is_ligature) b.cur().setComponent(id, movedComponent(b.cur(), so_far, last));
            try b.next();
        }
        last_id = b.cur().ligId();
        last = b.cur().ligCountInLigation();
        so_far += last;
        b.at += 1;
    }
    if (is_mark or last_id == 0) return;
    for (b.info.items[b.at..]) |*info| {
        if (info.ligId() != last_id or info.ligComponent() == 0) break;
        info.setComponent(id, movedComponent(info, so_far, last));
    }
}

fn movedComponent(info: *const Info, so_far: usize, last: usize) usize {
    const c: usize = info.ligComponent();
    return so_far - last + @min(if (c == 0) last else c, last);
}

fn reverseChain(a: *Applier, t: Table) bool {
    const b = a.b;
    if (a.nesting != 0) return false;
    const index = coverage(child(t, 2), b.cur().code) orelse return false;
    const back: usize = t.u16At(4);
    const ahead = 6 + back * 2;
    const ahead_count: usize = t.u16At(ahead);
    const replacements = ahead + 2 + ahead_count * 2;
    if (index >= t.u16At(replacements)) return false;
    if (!a.matchBack(back, t.from(6), .{ .covered = t })) return false;
    if (!a.matchAhead(ahead_count, t.from(ahead + 2), .{ .covered = t }, b.at + 1)) return false;
    const glyph = t.u16At(replacements + 2 + index * 2);
    a.setClass(glyph, 0, .none);
    b.cur().code = glyph;
    return true;
}

fn here(a: *Applier) *Buffer.Position {
    return &a.b.positions.items[a.b.at];
}

fn deviceDelta(a: *const Applier, t: Table, at: usize) i32 {
    if (!a.tables.variations.isMoved()) return 0;
    const device = child(t, at);
    if (device.u16At(4) != 0x8000) return 0;
    return @intFromFloat(@round(std.math.clamp(a.tables.variations.delta(device.u16At(0), device.u16At(2)), -1e6, 1e6)));
}

fn valueSize(format: u16) usize {
    return @as(usize, @popCount(format & 0xFF)) * 2;
}

fn applyValue(a: *const Applier, base: Table, start: usize, format: u16, to: *Buffer.Position) void {
    var at = start;
    for (0..8) |bit| {
        if (format >> @intCast(bit) & 1 == 0) continue;
        const v: i32 = if (bit < 4) base.i16At(at) else a.deviceDelta(base, at);
        at += 2;
        switch (bit & 3) {
            0 => to.x +|= v,
            1 => to.y +|= v,
            2 => to.advance +|= v,
            else => {},
        }
    }
}

fn adjust(a: *Applier, t: Table) bool {
    const index = coverage(child(t, 2), a.b.cur().code) orelse return false;
    const format = t.u16At(4);
    switch (t.u16At(0)) {
        1 => a.applyValue(t, 6, format, a.here()),
        2 => {
            if (index >= t.u16At(6)) return false;
            a.applyValue(t, 8 + index * valueSize(format), format, a.here());
        },
        else => return false,
    }
    a.b.at += 1;
    return true;
}

fn pairs(a: *Applier, t: Table) bool {
    const b = a.b;
    const index = coverage(child(t, 2), b.cur().code) orelse return false;
    var skipper: Skipper = .init(a, b.at, false, .any, .{});
    if (!skipper.next() or index >= t.u16At(8)) return false;
    const set = child(t, 10 + index * 2);
    const first = t.u16At(4);
    const second = t.u16At(6);
    const size = 2 + valueSize(first) + valueSize(second);
    const at = findPair(set, size, b.info.items[skipper.at].code) orelse return false;
    a.applyPair(set, at + 2, first, second, skipper.at);
    return true;
}

fn findPair(set: Table, size: usize, code: u32) ?usize {
    var low: usize = 0;
    var high: usize = @min(set.u16At(0), set.bytes.len / size);
    while (low < high) {
        const middle = (low + high) / 2;
        const g = set.u16At(2 + middle * size);
        if (g == code) return 2 + middle * size;
        if (g < code) low = middle + 1 else high = middle;
    }
    return null;
}

fn applyPair(a: *Applier, base: Table, at: usize, first: u16, second: u16, other: usize) void {
    a.applyValue(base, at, first, a.here());
    a.applyValue(base, at + valueSize(first), second, &a.b.positions.items[other]);
    a.b.at = other + @intFromBool(second & 0xFF != 0);
}

fn pairClasses(a: *Applier, t: Table) bool {
    const b = a.b;
    if (coverage(child(t, 2), b.cur().code) == null) return false;
    var skipper: Skipper = .init(a, b.at, false, .any, .{});
    if (!skipper.next()) return false;
    const c1: usize = classOf(child(t, 8), b.cur().code);
    const c2: usize = classOf(child(t, 10), b.info.items[skipper.at].code);
    const wide: usize = t.u16At(14);
    if (c1 >= t.u16At(12) or c2 >= wide) return false;
    const first = t.u16At(4);
    const second = t.u16At(6);
    a.applyPair(t, 16 + (c1 * wide + c2) * (valueSize(first) + valueSize(second)), first, second, skipper.at);
    return true;
}

fn anchor(a: *const Applier, t: Table) [2]i32 {
    const format = t.u16At(0);
    if (format == 0 or format > 3) return .{ 0, 0 };
    var out: [2]i32 = .{ t.i16At(2), t.i16At(4) };
    if (format == 3) {
        out[0] += a.deviceDelta(t, 6);
        out[1] += a.deviceDelta(t, 8);
    }
    return out;
}

fn cursive(a: *Applier, t: Table) bool {
    const b = a.b;
    const records: usize = t.u16At(4);
    const this = coverage(child(t, 2), b.cur().code) orelse return false;
    if (this >= records) return false;
    const entry = child(t, 6 + this * 4);
    if (entry.bytes.len == 0) return false;
    var skipper: Skipper = .init(a, b.at, false, .any, .{});
    if (!skipper.prev()) return false;
    const before = coverage(child(t, 2), b.info.items[skipper.at].code) orelse return false;
    if (before >= records) return false;
    const exit = child(t, 8 + before * 4);
    if (exit.bytes.len == 0) return false;
    const i = skipper.at;
    const j = b.at;
    a.joinCursive(i, j, a.anchor(exit), a.anchor(entry));
    b.at += 1;
    return true;
}

fn joinCursive(a: *Applier, i: usize, j: usize, exit: [2]i32, entry: [2]i32) void {
    const b = a.b;
    const pos = b.positions.items;
    if (b.right_to_left) {
        const d = exit[0] +| pos[i].x;
        pos[i].advance -|= d;
        pos[i].x -|= d;
        pos[j].advance = entry[0] +| pos[j].x;
    } else {
        pos[i].advance = exit[0] +| pos[i].x;
        const d = entry[0] +| pos[j].x;
        pos[j].advance -|= d;
        pos[j].x -|= d;
    }
    const reversed = a.flags & Tables.right_to_left != 0;
    const from = if (reversed) i else j;
    const parent = if (reversed) j else i;
    a.reverseChainOf(from, parent, 0);
    const chain_length = @as(i32, @intCast(parent)) - @as(i32, @intCast(from));
    pos[from].chain = chain_length;
    pos[from].kind = .cursive;
    pos[from].y = if (reversed) entry[1] -| exit[1] else exit[1] -| entry[1];
    b.seen.attachments = true;
    if (pos[parent].chain == -chain_length) {
        pos[parent].chain = 0;
        pos[parent].y = 0;
    }
}

fn reverseChainOf(a: *Applier, i: usize, new_parent: usize, depth: usize) void {
    const pos = a.b.positions.items;
    const length = pos[i].chain;
    if (depth > 64 or length == 0 or pos[i].kind != .cursive) return;
    pos[i].chain = 0;
    const j = attachedTo(i, length, pos.len) orelse return;
    if (j == new_parent) return;
    a.reverseChainOf(j, new_parent, depth + 1);
    pos[j].y = 0 -| pos[i].y;
    pos[j].chain = -length;
    pos[j].kind = .cursive;
}

fn attachedTo(i: usize, length: i32, count: usize) ?usize {
    const j = @as(i64, @intCast(i)) + length;
    return if (j < 0 or j >= count) null else @intCast(j);
}

fn attach(a: *Applier, marks: Table, mark_index: usize, matrix: Table, row: usize, classes: usize, to: usize) bool {
    const b = a.b;
    if (mark_index >= marks.u16At(0) or row >= matrix.u16At(0)) return false;
    const class: usize = marks.u16At(2 + mark_index * 4);
    if (class >= classes) return false;
    const target = child(matrix, 2 + (row * classes + class) * 2);
    if (target.bytes.len == 0) return false;
    const own = a.anchor(child(marks, 4 + mark_index * 4));
    const other = a.anchor(target);
    const base_y = a.crossOffset(to);
    const pos = a.here();
    pos.chain = @as(i32, @intCast(to)) - @as(i32, @intCast(b.at));
    pos.kind = .mark;
    pos.x = other[0] - own[0];
    pos.y = other[1] - own[1] +| base_y;
    b.seen.attachments = true;
    b.at += 1;
    return true;
}

fn crossOffset(a: *Applier, start: usize) i32 {
    const pos = a.b.positions.items;
    var at = start;
    var total = pos[at].y;
    var steps: usize = 0;
    while (pos[at].kind == .cursive and pos[at].chain != 0 and steps < pos.len) : (steps += 1) {
        a.b.spend(1);
        if (a.b.failed) break;
        at = attachedTo(at, pos[at].chain, pos.len) orelse break;
        total +|= pos[at].y;
    }
    return total;
}

fn acceptsBase(info: []const Info, at: usize, is_ligature: bool) bool {
    const i = &info[at];
    if (i.props & Buffer.multiplied == 0 or i.ligComponent() == 0) return true;
    if (is_ligature) return false;
    if (at == 0) return true;
    const p = &info[at - 1];
    return p.props & Buffer.mark != 0 or p.props & Buffer.multiplied == 0 or i.ligId() != p.ligId() or i.ligComponent() != p.ligComponent() + 1;
}

fn findBase(a: *Applier, covered: Table, is_ligature: bool) ?usize {
    const b = a.b;
    var skipper: Skipper = .init(a, b.at, false, .any, .{});
    skipper.flags = Tables.ignore_marks;
    if (a.base_until > b.at) {
        a.base_until = 0;
        a.last_base = null;
    }
    const info = b.info.items;
    var j = b.at;
    while (j > a.base_until) {
        j -= 1;
        b.spend(1);
        if (skipper.check(&info[j]) != .match) continue;
        if (!acceptsBase(info, j, is_ligature) and coverage(covered, info[j].code) == null) continue;
        a.last_base = j;
        break;
    }
    a.base_until = b.at;
    return a.last_base;
}

fn markToBase(a: *Applier, t: Table, is_ligature: bool) bool {
    const b = a.b;
    const mark_index = coverage(child(t, 2), b.cur().code) orelse return false;
    const covered = child(t, 4);
    const base = a.findBase(covered, is_ligature) orelse return false;
    const index = coverage(covered, b.info.items[base].code) orelse return false;
    const classes: usize = t.u16At(6);
    const marks = child(t, 8);
    const array = child(t, 10);
    if (!is_ligature) return a.attach(marks, mark_index, array, index, classes, base);
    if (index >= array.u16At(0)) return false;
    const matrix = child(array, 2 + index * 2);
    const count: usize = matrix.u16At(0);
    if (count == 0) return false;
    const own = b.cur();
    const id = b.info.items[base].ligId();
    const row = if (id != 0 and id == own.ligId() and own.ligComponent() > 0) @min(count, own.ligComponent()) - 1 else count - 1;
    return a.attach(marks, mark_index, matrix, row, classes, base);
}

fn markToMark(a: *Applier, t: Table) bool {
    const b = a.b;
    const own = b.cur();
    const mark_index = coverage(child(t, 2), own.code) orelse return false;
    var skipper: Skipper = .init(a, b.at, false, .any, .{});
    skipper.flags = a.flags & ~@as(u32, Tables.ignored);
    if (!skipper.prev()) return false;
    const other = &b.info.items[skipper.at];
    if (other.props & Buffer.mark == 0) return false;
    const fits = if (own.ligId() == other.ligId())
        own.ligId() == 0 or own.ligComponent() == other.ligComponent()
    else
        (own.ligId() > 0 and own.ligComponent() == 0) or (other.ligId() > 0 and other.ligComponent() == 0);
    if (!fits) return false;
    const index = coverage(child(t, 4), other.code) orelse return false;
    return a.attach(child(t, 8), mark_index, child(t, 10), index, t.u16At(6), skipper.at);
}

pub fn finishOffsets(b: *Buffer) void {
    if (!b.seen.attachments) return;
    const pos = b.positions.items;
    if (b.right_to_left) {
        var i = pos.len;
        while (i > 0) {
            i -= 1;
            propagate(b, i, 0);
        }
    } else for (0..pos.len) |i| propagate(b, i, 0);
}

fn propagate(b: *Buffer, i: usize, depth: usize) void {
    const pos = b.positions.items;
    const length = pos[i].chain;
    if (length == 0) return;
    pos[i].chain = 0;
    const j = attachedTo(i, length, pos.len) orelse return;
    if (depth >= 64) return;
    propagate(b, j, depth + 1);
    if (pos[i].kind == .cursive) {
        pos[i].y +|= pos[j].y;
        return;
    }
    pos[i].x +|= pos[j].x;
    const low = @min(i, j) + @intFromBool(b.right_to_left);
    const high = @max(i, j) + @intFromBool(b.right_to_left);
    b.spend(high - low);
    var between: i32 = 0;
    for (pos[low..high]) |p| between +|= p.advance;
    pos[i].x = if ((j < i) == b.right_to_left) pos[i].x +| between else pos[i].x -| between;
}

pub fn wouldApply(a: *Applier, index: usize, glyphs: []const u32, no_context: bool) Error!bool {
    const lookup = try a.lookupAt(index) orelse return false;
    for (lookup.parts) |part| if (wouldApplyPart(part, glyphs, no_context)) return true;
    return false;
}

fn wouldApplyPart(part: Lookup.Part, glyphs: []const u32, no_context: bool) bool {
    const t = part.table;
    switch (part.kind) {
        1, 2, 3, 8 => return glyphs.len == 1 and coverage(child(t, 2), glyphs[0]) != null,
        4 => {
            const index = coverage(child(t, 2), glyphs[0]) orelse return false;
            if (index >= t.u16At(4)) return false;
            const set = child(t, 6 + index * 2);
            for (0..@min(set.u16At(0), set.bytes.len / 2)) |i| {
                const l = child(set, 2 + i * 2);
                if (l.u16At(2) == glyphs.len and wouldMatch(l.from(4), .glyph, glyphs)) return true;
            }
            return false;
        },
        5 => return wouldContext(t, glyphs),
        6 => return wouldChain(t, glyphs, no_context),
        else => return false,
    }
}

fn wouldMatch(values: Table, matcher: Matcher, glyphs: []const u32) bool {
    for (glyphs[1..], 0..) |g, i| if (!matcher.matches(g, values.u16At(i * 2))) return false;
    return true;
}

fn wouldContext(t: Table, glyphs: []const u32) bool {
    if (t.u16At(0) == 3) return t.u16At(2) == glyphs.len and coverage(child(t, 6), glyphs[0]) != null and wouldMatch(t.from(8), .{ .covered = t }, glyphs);
    const by_class = t.u16At(0) == 2;
    const classes = child(t, 4);
    const index = if (by_class) classOf(classes, glyphs[0]) else coverage(child(t, 2), glyphs[0]) orelse return false;
    if (index >= t.u16At(if (by_class) 6 else 4)) return false;
    const set = child(t, @as(usize, if (by_class) 8 else 6) + index * 2);
    for (0..@min(set.u16At(0), set.bytes.len / 2)) |i| {
        const r = child(set, 2 + i * 2);
        if (r.u16At(0) == glyphs.len and wouldMatch(r.from(4), if (by_class) .{ .class = classes } else .glyph, glyphs)) return true;
    }
    return false;
}

fn wouldChain(t: Table, glyphs: []const u32, no_context: bool) bool {
    if (t.u16At(0) == 3) {
        const c: Chain = .{ .t = t.from(2), .skipped = 1 };
        if (c.inputCount() == 0 or coverage(child(t, c.inputStart() + 4), glyphs[0]) == null) return false;
        return wouldChainRule(c, .{ .covered = t }, glyphs, no_context);
    }
    const by_class = t.u16At(0) == 2;
    const classes = child(t, 6);
    const index = if (by_class) classOf(classes, glyphs[0]) else coverage(child(t, 2), glyphs[0]) orelse return false;
    if (index >= t.u16At(if (by_class) 10 else 4)) return false;
    const set = child(t, @as(usize, if (by_class) 12 else 6) + index * 2);
    for (0..@min(set.u16At(0), set.bytes.len / 2)) |i| {
        const c: Chain = .{ .t = child(set, 2 + i * 2) };
        if (c.inputCount() != 0 and wouldChainRule(c, if (by_class) .{ .class = classes } else .glyph, glyphs, no_context)) return true;
    }
    return false;
}

fn wouldChainRule(c: Chain, matcher: Matcher, glyphs: []const u32, no_context: bool) bool {
    if (no_context and (c.t.u16At(0) != 0 or c.t.u16At(c.aheadStart()) != 0)) return false;
    return c.inputCount() == glyphs.len and wouldMatch(c.t.from(c.inputStart() + 2 + c.skipped * 2), matcher, glyphs);
}

test "whether a chain with coverage tables would apply" {
    const words = [_]u16{ 3, 0, 1, 12, 0, 0, 1, 1, 5 };
    var bytes: [words.len * 2]u8 = undefined;
    for (words, 0..) |w, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], w, .big);
    try std.testing.expect(wouldChain(.{ .bytes = &bytes }, &.{5}, true));
    try std.testing.expect(!wouldChain(.{ .bytes = &bytes }, &.{6}, true));
}
