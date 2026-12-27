const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const Wanted = @import("../font/shape/Plan.zig").Wanted;
const tagOf = @import("../font/shape/unicode.zig").tagOf;
const eql = std.ascii.eqlIgnoreCase;

const State = enum(u2) { normal, enabled, disabled };

pub const Kerning = enum(u2) { auto, normal, none };
pub const Caps = enum(u3) { normal, small_caps, all_small_caps, petite_caps, all_petite_caps, unicase, titling_caps };
pub const Position = enum(u2) { normal, sub, super };
const Figures = enum(u2) { normal, lining_nums, oldstyle_nums };
const Spacing = enum(u2) { normal, proportional_nums, tabular_nums };
const Fractions = enum(u2) { normal, diagonal_fractions, stacked_fractions };
const Forms = enum(u3) { normal, jis78, jis83, jis90, jis04, simplified, traditional };
const Width = enum(u2) { normal, full_width, proportional_width };

pub const Variant = packed struct(u32) {
    common: State = .normal,
    discretionary: State = .normal,
    historical: State = .normal,
    contextual: State = .normal,
    kerning: Kerning = .auto,
    caps: Caps = .normal,
    position: Position = .normal,
    figures: Figures = .normal,
    spacing: Spacing = .normal,
    fractions: Fractions = .normal,
    ordinal: bool = false,
    slashed_zero: bool = false,
    forms: Forms = .normal,
    width: Width = .normal,
    ruby: bool = false,
    fast: bool = false,
    _: u2 = 0,

    const Group = enum { ligatures, caps, numeric, east_asian, position };

    fn clear(v: *Variant, group: Group) void {
        switch (group) {
            .ligatures => {
                v.common = .normal;
                v.discretionary = .normal;
                v.historical = .normal;
                v.contextual = .normal;
            },
            .caps => v.caps = .normal,
            .position => v.position = .normal,
            .numeric => {
                v.figures = .normal;
                v.spacing = .normal;
                v.fractions = .normal;
                v.ordinal = false;
                v.slashed_zero = false;
            },
            .east_asian => {
                v.forms = .normal;
                v.width = .normal;
                v.ruby = false;
            },
        }
    }

    fn take(v: *Variant, group: Group, part: []const u8) bool {
        switch (group) {
            .ligatures => {
                const negated = std.ascii.startsWithIgnoreCase(part, "no-");
                const name = if (negated) part[3..] else part;
                const state: State = if (negated) .disabled else .enabled;
                if (eql(name, "common-ligatures")) v.common = state else if (eql(name, "discretionary-ligatures")) v.discretionary = state else if (eql(name, "historical-ligatures")) v.historical = state else if (eql(name, "contextual") and !negated) v.contextual = state else if (eql(part, "no-contextual")) v.contextual = state else return false;
            },
            .caps => v.caps = keyword(Caps, part) orelse return false,
            .position => v.position = keyword(Position, part) orelse return false,
            .numeric => if (keyword(Figures, part)) |k| {
                v.figures = k;
            } else if (keyword(Spacing, part)) |k| {
                v.spacing = k;
            } else if (keyword(Fractions, part)) |k| {
                v.fractions = k;
            } else if (eql(part, "ordinal")) {
                v.ordinal = true;
            } else if (eql(part, "slashed-zero")) {
                v.slashed_zero = true;
            } else return false,
            .east_asian => if (keyword(Forms, part)) |k| {
                v.forms = k;
            } else if (keyword(Width, part)) |k| {
                v.width = k;
            } else if (eql(part, "ruby")) {
                v.ruby = true;
            } else return false,
        }
        return true;
    }

    fn set(v: *Variant, group: Group, value: []const u8) bool {
        var new = v.*;
        new.clear(group);
        if (group == .ligatures and eql(value, "none")) {
            inline for (.{ "common", "discretionary", "historical", "contextual" }) |name| @field(new, name) = .disabled;
        } else if (!eql(value, "normal")) {
            var it: parser.ValueIterator = .{ .text = value };
            while (it.next()) |part| if (eql(part, "normal") or !new.take(group, part)) return false;
        }
        v.* = new;
        return true;
    }

    pub fn setLigatures(v: *Variant, value: []const u8) bool {
        return v.set(.ligatures, value);
    }

    pub fn setCaps(v: *Variant, value: []const u8) bool {
        return v.set(.caps, value);
    }

    pub fn setNumeric(v: *Variant, value: []const u8) bool {
        return v.set(.numeric, value);
    }

    pub fn setEastAsian(v: *Variant, value: []const u8) bool {
        return v.set(.east_asian, value);
    }

    pub fn setPosition(v: *Variant, value: []const u8) bool {
        return v.set(.position, value);
    }

    pub fn setAll(v: *Variant, value: []const u8) bool {
        var new = v.*;
        inline for (std.meta.tags(Group)) |g| new.clear(g);
        if (eql(value, "none")) {
            _ = new.set(.ligatures, value);
        } else if (!eql(value, "normal")) {
            var it: parser.ValueIterator = .{ .text = value };
            while (it.next()) |part| {
                if (eql(part, "normal")) return false;
                inline for (std.meta.tags(Group)) |g| {
                    if (new.take(g, part)) break;
                } else return false;
            }
        }
        v.* = new;
        return true;
    }

    pub fn reset(v: *Variant) void {
        const fast = v.fast;
        v.* = .{ .fast = fast };
    }

    pub fn text(v: Variant, a: Allocator, group: Group) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        switch (group) {
            .ligatures => {
                if (v.common == .disabled and v.discretionary == .disabled and v.historical == .disabled and v.contextual == .disabled) return "none";
                inline for (.{ .{ "common", "common-ligatures" }, .{ "discretionary", "discretionary-ligatures" }, .{ "historical", "historical-ligatures" }, .{ "contextual", "contextual" } }) |x| switch (@field(v, x[0])) {
                    .normal => {},
                    .enabled => try put(&out, a, x[1]),
                    .disabled => try put(&out, a, "no-" ++ x[1]),
                };
            },
            .caps => if (v.caps != .normal) try put(&out, a, @tagName(v.caps)),
            .position => if (v.position != .normal) try put(&out, a, @tagName(v.position)),
            .numeric => {
                inline for (.{ "figures", "spacing", "fractions" }) |name| if (@field(v, name) != .normal) try put(&out, a, @tagName(@field(v, name)));
                if (v.ordinal) try put(&out, a, "ordinal");
                if (v.slashed_zero) try put(&out, a, "slashed-zero");
            },
            .east_asian => {
                inline for (.{ "forms", "width" }) |name| if (@field(v, name) != .normal) try put(&out, a, @tagName(@field(v, name)));
                if (v.ruby) try put(&out, a, "ruby");
            },
        }
        return if (out.items.len == 0) "normal" else out.items;
    }

    pub fn wholeText(v: Variant, a: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (std.meta.tags(Group)) |g| {
            const part = try v.text(a, g);
            if (!std.mem.eql(u8, part, "normal")) try put(&out, a, part);
        }
        return if (out.items.len == 0) "normal" else out.items;
    }

    fn list(v: Variant, out: *List, is_spaced: bool) void {
        if (v.kerning == .none or (v.fast and v.kerning == .auto)) out.add("kern", 0);
        if (v.common == .disabled or (v.common == .normal and (is_spaced or v.fast))) {
            out.add("liga", 0);
            out.add("clig", 0);
        }
        if (v.discretionary == .enabled) out.add("dlig", 1);
        if (v.historical == .enabled) out.add("hlig", 1);
        if (v.contextual == .disabled) out.add("calt", 0);
        switch (v.caps) {
            .normal => {},
            .small_caps => out.add("smcp", 1),
            .all_small_caps => {
                out.add("smcp", 1);
                out.add("c2sc", 1);
            },
            .petite_caps => out.add("pcap", 1),
            .all_petite_caps => {
                out.add("pcap", 1);
                out.add("c2pc", 1);
            },
            .unicase => out.add("unic", 1),
            .titling_caps => out.add("titl", 1),
        }
        if (v.position == .sub) out.add("subs", 1);
        if (v.position == .super) out.add("sups", 1);
        if (v.figures == .lining_nums) out.add("lnum", 1);
        if (v.figures == .oldstyle_nums) out.add("onum", 1);
        if (v.spacing == .proportional_nums) out.add("pnum", 1);
        if (v.spacing == .tabular_nums) out.add("tnum", 1);
        if (v.fractions == .diagonal_fractions) out.add("frac", 1);
        if (v.fractions == .stacked_fractions) out.add("afrc", 1);
        if (v.ordinal) out.add("ordn", 1);
        if (v.slashed_zero) out.add("zero", 1);
        switch (v.forms) {
            .normal => {},
            .jis78 => out.add("jp78", 1),
            .jis83 => out.add("jp83", 1),
            .jis90 => out.add("jp90", 1),
            .jis04 => out.add("jp04", 1),
            .simplified => out.add("smpl", 1),
            .traditional => out.add("trad", 1),
        }
        if (v.width == .full_width) out.add("fwid", 1);
        if (v.width == .proportional_width) out.add("pwid", 1);
        if (v.ruby) out.add("ruby", 1);
    }
};

fn keyword(comptime T: type, value: []const u8) ?T {
    var buffer: [32]u8 = undefined;
    if (value.len > buffer.len) return null;
    for (value, 0..) |c, i| buffer[i] = if (c == '-') '_' else if (c == '_') return null else std.ascii.toLower(c);
    const k = std.meta.stringToEnum(T, buffer[0..value.len]) orelse return null;
    return if (k == .normal) null else k;
}

fn put(out: *std.ArrayList(u8), a: Allocator, name: []const u8) Allocator.Error!void {
    if (out.items.len > 0) try out.append(a, ' ');
    for (name) |c| try out.append(a, if (c == '_') '-' else c);
}

pub const List = struct {
    items: [96]Wanted = undefined,
    count: usize = 0,

    fn add(l: *List, comptime name: *const [4]u8, value: u32) void {
        l.addTag(comptime tagOf(name), value);
    }

    fn addTag(l: *List, tag: u32, value: u32) void {
        for (l.items[0..l.count]) |*i| if (i.tag == tag) {
            i.value = value;
            return;
        };
        if (l.count == l.items.len) return;
        l.items[l.count] = .{ .tag = tag, .value = value };
        l.count += 1;
    }

    pub fn of(v: Variant, settings: []const u8, is_spaced: bool) List {
        var l: List = .{};
        v.list(&l, is_spaced);
        _ = readSettings(settings, &l);
        return l;
    }

    pub fn slice(l: *const List) []const Wanted {
        return l.items[0..l.count];
    }
};

fn readSettings(value: []const u8, out: ?*List) bool {
    if (value.len == 0 or eql(value, "normal")) return true;
    var pos: usize = 0;
    while (true) {
        const end = parser.scanTo(value, pos, ",");
        var part = parser.trim(value[pos..end]);
        if (part.len < 6 or (part[0] != '"' and part[0] != '\'') or part[5] != part[0]) return false;
        const tag = part[1..5];
        for (tag) |c| if (c < 0x20 or c > 0x7E) return false;
        part = parser.trim(part[6..]);
        const number: u32 = if (part.len == 0 or eql(part, "on")) 1 else if (eql(part, "off")) 0 else std.fmt.parseInt(u31, part, 10) catch return false;
        if (out) |o| o.addTag(tagOf(tag), number);
        if (end >= value.len) return true;
        pos = end + 1;
    }
}

pub fn isValidSettings(value: []const u8) bool {
    return readSettings(value, null);
}

test "variants and settings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var v: Variant = .{};
    try std.testing.expect(v.setAll("small-caps no-common-ligatures Tabular-Nums slashed-zero"));
    try std.testing.expectEqualStrings("no-common-ligatures small-caps tabular-nums slashed-zero", try v.wholeText(a));
    try std.testing.expect(!v.setNumeric("tabular-nums nonsense"));
    try std.testing.expect(!v.setLigatures("normal contextual"));
    try std.testing.expect(!v.setCaps("small_caps"));
    try std.testing.expect(v.setLigatures("none"));
    try std.testing.expectEqualStrings("none", try v.text(a, .ligatures));
    const l: List = .of(v, "'liga', \"ss01\" 3, 'calt' off", false);
    const expected = [_]Wanted{ .{ .tag = tagOf("liga"), .value = 1 }, .{ .tag = tagOf("clig"), .value = 0 }, .{ .tag = tagOf("calt"), .value = 0 }, .{ .tag = tagOf("smcp"), .value = 1 }, .{ .tag = tagOf("tnum"), .value = 1 }, .{ .tag = tagOf("zero"), .value = 1 }, .{ .tag = tagOf("ss01"), .value = 3 } };
    try std.testing.expectEqualSlices(Wanted, &expected, l.slice());
    try std.testing.expectEqual(2, List.of(.{}, "", true).count);
    for ([_][]const u8{ "liga", "'liga", "'lig'", "'liga' -1", "'liga' 1 2", "'liga',", "'liga' 99999999999", "'lig\x01'" }) |bad| try std.testing.expect(!isValidSettings(bad));
}
