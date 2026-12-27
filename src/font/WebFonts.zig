const std = @import("std");
const Allocator = std.mem.Allocator;
const Library = @import("Library.zig");
const parser = @import("../css/parser.zig");
const Face = Library.Face;

const WebFonts = @This();

arena: Allocator,
lib: *Library,
context: *anyopaque,
wants: *const fn (*anyopaque) Allocator.Error!void,
entries: std.ArrayList(*Entry) = .empty,
all: std.ArrayList(*Entry) = .empty,
selections: std.HashMapUnmanaged(Library.Request, ?*Selection, Library.RequestContext, 80) = .empty,

pub const Source = union(enum) { url: []const u8, local: []const u8 };

pub const Descriptors = struct {
    family: []const u8 = "",
    style: []const u8 = "normal",
    weight: []const u8 = "normal",
    stretch: []const u8 = "normal",
    range: []const u8 = "U+0-10FFFF",
    display: []const u8 = "auto",
};

pub const Entry = struct {
    id: u32,
    text: Descriptors,
    family: []const u8,
    weight: [2]u16,
    is_italic: bool,
    ranges: []const [2]u21,
    sources: []const Source,
    base: []const u8 = "",
    key: ?[]const u8 = null,
    next_source: usize = 0,
    state: enum { unloaded, loading, loaded, failed } = .unloaded,
    is_wanted: bool = false,
    blocks_load: bool = false,
    font: ?Library.Adopted = null,
    local: ?*Face = null,

    fn covers(e: *const Entry, cp: u21) bool {
        if (e.ranges.len == 0) return true;
        for (e.ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
        return false;
    }

    fn face(e: *Entry, lib: *Library, request: Library.Request) Allocator.Error!?*Face {
        const f = e.local orelse try lib.adoptedFace(e.font orelse return null, std.math.clamp(request.weight, e.weight[0], e.weight[1])) orelse return null;
        return try lib.synthesize(f, .{
            .weight = request.allowed.weight and request.weight >= 600 and e.weight[1] < 600,
            .style = request.allowed.style and request.italic and !e.is_italic,
        });
    }
};

const Option = union(enum) { group: []const *Entry, system: *Face };

pub const Selection = struct {
    fonts: *WebFonts,
    options: []const Option,
    request: Library.Request,
    base: *Face,
    is_plain: bool,
    id: u64,

    pub fn faceFor(s: *const Selection, cp: u21, as_emoji: bool) Allocator.Error!*Face {
        for (s.options) |o| switch (o) {
            .system => |f| return s.fonts.lib.faceFor(f, cp, as_emoji),
            .group => |entries| {
                var i = entries.len;
                while (i > 0) {
                    i -= 1;
                    const e = entries[i];
                    if (!e.covers(cp)) continue;
                    if (e.state == .unloaded) try s.fonts.want(e);
                    const f = try e.face(s.fonts.lib, s.request) orelse continue;
                    if (f.font().glyphIndex(cp) != 0) return f;
                }
            },
        };
        return s.fonts.lib.faceFor(s.base, cp, as_emoji);
    }
};

pub const Choice = struct { face: *Face, web: ?*const Selection };

pub fn want(w: *WebFonts, e: *Entry) Allocator.Error!void {
    if (e.is_wanted or e.state != .unloaded) return;
    e.is_wanted = true;
    try w.wants(w.context);
}

pub fn select(w: *WebFonts, request: Library.Request) Allocator.Error!Choice {
    if (w.entries.items.len == 0) return .{ .face = try w.lib.select(request), .web = null };
    const found = w.selections.get(request) orelse blk: {
        const made = try w.build(request);
        var key = request;
        key.families = try w.arena.dupe(u8, request.families);
        try w.selections.put(w.arena, key, made);
        break :blk made;
    };
    const s = found orelse return .{ .face = try w.lib.select(request), .web = null };
    return .{ .face = s.base, .web = s };
}

fn build(w: *WebFonts, request: Library.Request) Allocator.Error!?*Selection {
    var options: std.ArrayList(Option) = .empty;
    var has_web = false;
    var primary: ?*Face = null;
    var it: Families = .{ .text = request.families };
    var buffer: [128]u8 = undefined;
    while (it.next(&buffer)) |family| {
        const group = try w.matching(family, request);
        if (group.len > 0) {
            has_web = true;
            try options.append(w.arena, .{ .group = group });
            var i = group.len;
            while (primary == null and i > 0) {
                i -= 1;
                if (group[i].covers(' ')) primary = try group[i].face(w.lib, request);
            }
        } else if (try w.lib.matchFamily(family, request)) |f| {
            try options.append(w.arena, .{ .system = f });
            break;
        }
    }
    if (!has_web) return null;
    const last = options.items[options.items.len - 1];
    if (last != .system) try options.append(w.arena, .{ .system = try w.lib.select(.{ .families = "", .weight = request.weight, .italic = request.italic, .allowed = request.allowed }) });
    const s = try w.arena.create(Selection);
    w.lib.selection_count += 1;
    s.* = .{ .fonts = w, .options = options.items, .request = request, .base = primary orelse options.items[options.items.len - 1].system, .is_plain = true, .id = w.lib.selection_count };
    s.is_plain = for (0x20..0x7F) |c| {
        if (!try isPlainAt(s, @intCast(c))) break false;
    } else true;
    return s;
}

fn isPlainAt(s: *const Selection, cp: u21) Allocator.Error!bool {
    for (s.options) |o| switch (o) {
        .system => |f| return f == s.base,
        .group => |entries| {
            var i = entries.len;
            while (i > 0) {
                i -= 1;
                const e = entries[i];
                if (!e.covers(cp)) continue;
                if (e.state == .unloaded) return false;
                const f = try e.face(s.fonts.lib, s.request) orelse continue;
                if (f.font().glyphIndex(cp) != 0) return f == s.base;
            }
        },
    };
    return false;
}

const Families = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(f: *Families, buffer: *[128]u8) ?[]const u8 {
        while (f.pos < f.text.len) {
            const end = parser.scanTo(f.text, f.pos, ",");
            const name = parser.trim(f.text[f.pos..end]);
            f.pos = end + 1;
            const inner = std.mem.trim(u8, name, "\"'");
            if (inner.len == 0 or inner.len > buffer.len) continue;
            return std.ascii.lowerString(buffer, inner);
        }
        return null;
    }
};

fn matching(w: *WebFonts, family: []const u8, request: Library.Request) Allocator.Error![]const *Entry {
    var best: u32 = std.math.maxInt(u32);
    for (w.entries.items) |e| if (std.mem.eql(u8, e.family, family)) {
        best = @min(best, distance(e, request));
    };
    if (best == std.math.maxInt(u32)) return &.{};
    var out: std.ArrayList(*Entry) = .empty;
    for (w.entries.items) |e| {
        if (std.mem.eql(u8, e.family, family) and distance(e, request) == best) try out.append(w.arena, e);
    }
    return out.items;
}

fn distance(e: *const Entry, request: Library.Request) u32 {
    const w: u32 = request.weight;
    const style: u32 = if (e.is_italic != request.italic) 10000 else 0;
    if (w >= e.weight[0] and w <= e.weight[1]) return style;
    const is_heavier = e.weight[0] > w;
    const gap = if (is_heavier) e.weight[0] - w else w - e.weight[1];
    if (w >= 400 and w <= 500 and is_heavier and e.weight[0] <= 500) return style + gap;
    const prefers_heavier = w > 500;
    return style + 200 + gap + @as(u32, if (is_heavier != prefers_heavier) 2000 else 0);
}

pub fn changed(w: *WebFonts) void {
    w.selections.clearRetainingCapacity();
}

pub fn find(w: *const WebFonts, id: u32) ?*Entry {
    for (w.all.items) |e| if (e.id == id) return e;
    return null;
}

pub fn contains(w: *const WebFonts, e: *const Entry) bool {
    return std.mem.findScalar(*const Entry, @ptrCast(w.entries.items), e) != null;
}

pub fn create(w: *WebFonts, d: Descriptors, sources: []const Source, base: []const u8) Allocator.Error!?*Entry {
    const a = w.arena;
    const family = std.mem.trim(u8, d.family, " \t\r\n\"'");
    if (family.len == 0) return null;
    const e = try a.create(Entry);
    e.* = .{
        .id = @intCast(w.all.items.len + 1),
        .text = .{
            .family = try a.dupe(u8, d.family),
            .style = try a.dupe(u8, d.style),
            .weight = try a.dupe(u8, d.weight),
            .stretch = try a.dupe(u8, d.stretch),
            .range = try a.dupe(u8, d.range),
            .display = try a.dupe(u8, d.display),
        },
        .family = try std.ascii.allocLowerString(a, family),
        .weight = parseWeight(d.weight) orelse return null,
        .is_italic = parseStyle(d.style) orelse return null,
        .ranges = try parseRanges(a, d.range) orelse return null,
        .sources = sources,
        .base = try a.dupe(u8, base),
    };
    try w.all.append(a, e);
    return e;
}

pub fn sync(w: *WebFonts, rules: []const Rule) Allocator.Error!void {
    var next: std.ArrayList(*Entry) = .empty;
    for (rules) |r| {
        const key = try std.mem.concat(w.arena, u8, &.{ r.base, "\n", r.body });
        const known = for (w.entries.items) |e| {
            if (e.key) |k| if (std.mem.eql(u8, k, key)) break e;
        } else null;
        if (known) |e| {
            if (std.mem.findScalar(*Entry, next.items, e) == null) try next.append(w.arena, e);
            continue;
        }
        var d: Descriptors = .{};
        var source: []const u8 = "";
        var pos: usize = 0;
        while (pos < r.body.len) {
            const end = parser.scanTo(r.body, pos, ";");
            const part = r.body[pos..end];
            pos = end + 1;
            const colon = std.mem.findScalar(u8, part, ':') orelse continue;
            const name = parser.trim(part[0..colon]);
            const value = parser.trim(part[colon + 1 ..]);
            const eql = std.ascii.eqlIgnoreCase;
            if (eql(name, "font-family")) d.family = std.mem.trim(u8, value, "\"'");
            if (eql(name, "font-style")) d.style = value;
            if (eql(name, "font-weight")) d.weight = value;
            if (eql(name, "font-stretch")) d.stretch = value;
            if (eql(name, "unicode-range")) d.range = value;
            if (eql(name, "font-display")) d.display = value;
            if (eql(name, "src")) if ((try parseSources(w.arena, value)).len > 0) {
                source = value;
            };
        }
        if (source.len == 0) continue;
        const e = try w.create(d, try parseSources(w.arena, source), r.base) orelse continue;
        e.key = key;
        try next.append(w.arena, e);
    }
    for (w.entries.items) |e| if (e.key == null) try next.append(w.arena, e);
    if (std.mem.eql(*Entry, next.items, w.entries.items)) return;
    w.entries = next;
    w.changed();
}

pub const Rule = struct { body: []const u8, base: []const u8 };

fn parseWeight(text: []const u8) ?[2]u16 {
    var out: [2]u16 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |word| : (n += 1) {
        if (n == 2) return null;
        out[n] = if (std.ascii.eqlIgnoreCase(word, "normal") or std.ascii.eqlIgnoreCase(word, "auto")) 400 else if (std.ascii.eqlIgnoreCase(word, "bold")) 700 else blk: {
            const v = std.fmt.parseFloat(f32, word) catch return null;
            if (!(v >= 1 and v <= 1000)) return null;
            break :blk @round(v);
        };
    }
    if (n == 0) return null;
    if (n == 1) out[1] = out[0];
    return if (out[0] <= out[1]) out else .{ out[1], out[0] };
}

fn parseStyle(text: []const u8) ?bool {
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(text, "normal") or eql(text, "auto")) return false;
    if (eql(text, "italic") or std.ascii.startsWithIgnoreCase(text, "oblique")) return true;
    return null;
}

fn parseRanges(a: Allocator, text: []const u8) Allocator.Error!?[]const [2]u21 {
    var out: std.ArrayList([2]u21) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const part = parser.trim(raw);
        if (part.len < 3 or !std.ascii.startsWithIgnoreCase(part, "u+")) return null;
        const body = part[2..];
        var from: u32 = 0;
        var to: u32 = 0;
        if (std.mem.findScalar(u8, body, '-')) |dash| {
            from = std.fmt.parseInt(u24, body[0..dash], 16) catch return null;
            to = std.fmt.parseInt(u24, body[dash + 1 ..], 16) catch return null;
        } else {
            if (body.len > 6) return null;
            var seen = false;
            for (body) |c| {
                if (c == '?') seen = true else if (seen) return null;
                from = from * 16 + if (c == '?') 0 else std.fmt.charToDigit(c, 16) catch return null;
                to = to * 16 + if (c == '?') 15 else std.fmt.charToDigit(c, 16) catch return null;
            }
        }
        if (from > to or to > 0x10FFFF) return null;
        try out.append(a, .{ @intCast(from), @intCast(to) });
    }
    if (out.items.len == 1 and out.items[0][0] == 0 and out.items[0][1] == 0x10FFFF) return &.{};
    return out.items;
}

pub fn parseSources(a: Allocator, text: []const u8) Allocator.Error![]const Source {
    var out: std.ArrayList(Source) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const end = parser.scanTo(text, pos, ",");
        const part = parser.trim(text[pos..end]);
        pos = end + 1;
        const is_url = std.ascii.startsWithIgnoreCase(part, "url(");
        if (!is_url and !std.ascii.startsWithIgnoreCase(part, "local(")) continue;
        const open = std.mem.findScalar(u8, part, '(').? + 1;
        const close = parser.scanTo(part, open, ")");
        const inner = try a.dupe(u8, std.mem.trim(u8, part[open..close], " \t\r\n\"'"));
        if (inner.len == 0) continue;
        if (!is_url) {
            try out.append(a, .{ .local = try std.ascii.allocLowerString(a, inner) });
            continue;
        }
        const rest = part[@min(close + 1, part.len)..];
        if (std.ascii.findIgnoreCase(rest, "format(")) |at| {
            const start = at + "format(".len;
            const format = std.mem.trim(u8, rest[start..parser.scanTo(rest, start, ")")], " \t\r\n\"'");
            const known = for ([_][]const u8{ "woff2", "woff", "truetype", "opentype", "woff2-variations", "woff-variations", "truetype-variations", "opentype-variations" }) |f| {
                if (std.ascii.eqlIgnoreCase(f, format)) break true;
            } else false;
            if (!known) continue;
        }
        try out.append(a, .{ .url = inner });
    }
    return out.items;
}

pub fn matched(w: *WebFonts, a: Allocator, request: Library.Request, text: []const u8) Allocator.Error![]const *Entry {
    var out: std.ArrayList(*Entry) = .empty;
    var it: Families = .{ .text = request.families };
    var buffer: [128]u8 = undefined;
    while (it.next(&buffer)) |family| for (try w.matching(family, request)) |e| {
        var pos: usize = 0;
        while (pos < text.len) if (e.covers(Library.decode(text, &pos))) {
            try out.append(a, e);
            break;
        };
    };
    return out.items;
}

test "ranges, weights and sources" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ranges = (try parseRanges(a, "U+0-FF, u+4??, U+1F600")).?;
    try std.testing.expectEqualSlices([2]u21, &.{ .{ 0, 0xFF }, .{ 0x400, 0x4FF }, .{ 0x1F600, 0x1F600 } }, ranges);
    for ([_][]const u8{ "", "U+", "U+5-4", "U+110000", "U+4?4", "4" }) |bad| try std.testing.expectEqual(null, try parseRanges(a, bad));
    try std.testing.expectEqual([2]u16{ 100, 900 }, parseWeight("100 900").?);
    try std.testing.expectEqual(null, parseWeight("heavy"));
    const sources = try parseSources(a, "url(a.eot?#iefix) format('embedded-opentype'), local('X Y'), url(\"a,b.woff2\") format(\"woff2\"), url(a.svg#x) format('svg'), url(c.ttf)");
    try std.testing.expectEqual(3, sources.len);
    try std.testing.expectEqualStrings("x y", sources[0].local);
    try std.testing.expectEqualStrings("a,b.woff2", sources[1].url);
    try std.testing.expectEqualStrings("c.ttf", sources[2].url);
}
