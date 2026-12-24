const std = @import("std");
const Allocator = std.mem.Allocator;
const tables = @import("unicode_tables.zig");
const String = @import("string.zig").String;

fn findRun(runs: []const tables.CaseRun, c: u21) ?u21 {
    var low: usize = 0;
    var high: usize = runs.len;
    while (low < high) {
        const mid = (low + high) / 2;
        const r = runs[mid];
        if (c < r[0]) high = mid else if (c > r[1]) low = mid + 1 else {
            if ((c - r[0]) % r[2] != 0) return null;
            return @intCast(@as(i32, c) + r[3]);
        }
    }
    return null;
}

fn findSpecial(list: []const tables.Special, c: u21) ?[]const u16 {
    var low: usize = 0;
    var high: usize = list.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (c < list[mid][0]) high = mid else if (c > list[mid][0]) low = mid + 1 else return list[mid][1];
    }
    return null;
}

pub fn simpleUpper(c: u21) u21 {
    if (c < 0x80) return if (c >= 'a' and c <= 'z') c - 32 else c;
    return findRun(&tables.upper_runs, c) orelse c;
}

pub fn simpleLower(c: u21) u21 {
    if (c < 0x80) return if (c >= 'A' and c <= 'Z') c + 32 else c;
    return findRun(&tables.lower_runs, c) orelse c;
}

pub fn canonicalize(c: u21, unicode: bool) u21 {
    if (c < 0x80) return if (c >= 'a' and c <= 'z') c - 32 else c;
    if (unicode) {
        if (c == 0x1E9E) return 0xDF;
        if (c == 0x130) return c;
        return simpleUpper(simpleLower(simpleUpper(c)));
    }
    const u = simpleUpper(c);
    if (u < 0x80 or u > 0xFFFF and c <= 0xFFFF) return c;
    return u;
}

fn appendCodePoint(gpa: Allocator, out: *std.ArrayList(u16), c: u21) Allocator.Error!void {
    if (c < 0x10000) return out.append(gpa, @intCast(c));
    try out.append(gpa, @intCast(0xD800 + ((c - 0x10000) >> 10)));
    try out.append(gpa, @intCast(0xDC00 + ((c - 0x10000) & 0x3FF)));
}

fn isCased(c: u21) bool {
    return has(property("Cased").?, c);
}

fn isIgnorable(c: u21) bool {
    return has(property("Case_Ignorable").?, c);
}

fn finalSigma(text: String.Slice, at: usize) bool {
    var i = at;
    const before = while (i > 0) {
        i -= 1;
        var c: u21 = text.at(i);
        if (c >= 0xDC00 and c < 0xE000 and i > 0) {
            i -= 1;
            c = text.codePointAt(i)[0];
        }
        if (isIgnorable(c)) continue;
        break isCased(c);
    } else false;
    if (!before) return false;
    i = at + 1;
    while (i < text.len()) {
        const c, const n = text.codePointAt(i);
        i += n;
        if (isIgnorable(c)) continue;
        return !isCased(c);
    }
    return true;
}

pub fn convertCase(gpa: Allocator, text: String.Slice, upper: bool) Allocator.Error!std.ArrayList(u16) {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len());
    var i: usize = 0;
    while (i < text.len()) {
        const c, const n = text.codePointAt(i);
        if (c < 0x80) {
            try out.append(gpa, @intCast(if (upper) simpleUpper(c) else simpleLower(c)));
        } else if (!upper and c == 0x3A3) {
            try out.append(gpa, if (finalSigma(text, i)) 0x3C2 else 0x3C3);
        } else if (findSpecial(if (upper) &tables.upper_special else &tables.lower_special, c)) |s| {
            try out.appendSlice(gpa, s);
        } else try appendCodePoint(gpa, &out, if (upper) simpleUpper(c) else simpleLower(c));
        i += n;
    }
    return out;
}

pub fn property(name: []const u8) ?[]const u21 {
    for (&tables.binary) |*b| if (std.mem.eql(u8, b.name, name) or std.mem.eql(u8, b.alias, name)) return b.edges;
    return null;
}

pub fn has(edges: []const u21, c: u21) bool {
    var low: usize = 0;
    var high: usize = edges.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (edges[mid] <= c) low = mid + 1 else high = mid;
    }
    return low & 1 == 1;
}

pub const Range = [2]u21;

fn addEdges(gpa: Allocator, out: *std.ArrayList(Range), edges: []const u21) Allocator.Error!void {
    var i: usize = 0;
    while (i + 1 < edges.len) : (i += 2) try out.append(gpa, .{ edges[i], edges[i + 1] - 1 });
}

fn addRuns(gpa: Allocator, out: *std.ArrayList(Range), runs: []const u32, wanted: u64, index: ?u8) Allocator.Error!void {
    for (runs, 0..) |r, i| {
        const k: u8 = @truncate(r);
        if (if (index) |x| k != x else k > 63 or wanted >> @intCast(k) & 1 == 0) continue;
        const end: u21 = if (i + 1 < runs.len) @intCast((runs[i + 1] >> 8) - 1) else 0x10FFFF;
        try out.append(gpa, .{ @intCast(r >> 8), end });
    }
}

const category_names = [_]struct { []const u8, []const u8 }{
    .{ "Lu", "Uppercase_Letter" },    .{ "Ll", "Lowercase_Letter" },  .{ "Lt", "Titlecase_Letter" },  .{ "Lm", "Modifier_Letter" },
    .{ "Lo", "Other_Letter" },        .{ "Mn", "Nonspacing_Mark" },   .{ "Mc", "Spacing_Mark" },      .{ "Me", "Enclosing_Mark" },
    .{ "Nd", "Decimal_Number" },      .{ "Nl", "Letter_Number" },     .{ "No", "Other_Number" },      .{ "Pc", "Connector_Punctuation" },
    .{ "Pd", "Dash_Punctuation" },    .{ "Ps", "Open_Punctuation" },  .{ "Pe", "Close_Punctuation" }, .{ "Pi", "Initial_Punctuation" },
    .{ "Pf", "Final_Punctuation" },   .{ "Po", "Other_Punctuation" }, .{ "Sm", "Math_Symbol" },       .{ "Sc", "Currency_Symbol" },
    .{ "Sk", "Modifier_Symbol" },     .{ "So", "Other_Symbol" },      .{ "Zs", "Space_Separator" },   .{ "Zl", "Line_Separator" },
    .{ "Zp", "Paragraph_Separator" }, .{ "Cc", "Control" },           .{ "Cf", "Format" },            .{ "Cs", "Surrogate" },
    .{ "Co", "Private_Use" },         .{ "Cn", "Unassigned" },        .{ "L", "Letter" },             .{ "M", "Mark" },
    .{ "N", "Number" },               .{ "P", "Punctuation" },        .{ "S", "Symbol" },             .{ "Z", "Separator" },
    .{ "C", "Other" },                .{ "LC", "Cased_Letter" },      .{ "Nd", "digit" },             .{ "P", "punct" },
    .{ "Cc", "cntrl" },               .{ "M", "Combining_Mark" },
};

fn categoryMask(name: []const u8) ?u64 {
    for (category_names) |n| {
        if (!std.mem.eql(u8, n[0], name) and !std.mem.eql(u8, n[1], name)) continue;
        if (std.mem.eql(u8, n[0], "LC")) return 0b111;
        var mask: u64 = 0;
        for (tables.categories, 0..) |c, i| if (std.mem.startsWith(u8, c, n[0])) {
            mask |= @as(u64, 1) << @intCast(i);
        };
        return mask;
    }
    return null;
}

pub fn addProperty(gpa: Allocator, out: *std.ArrayList(Range), name: []const u8, value: ?[]const u8) (Allocator.Error || error{Unknown})!void {
    const eql = std.mem.eql;
    if (value) |v| {
        if (eql(u8, name, "General_Category") or eql(u8, name, "gc")) return addRuns(gpa, out, &tables.category_runs, categoryMask(v) orelse return error.Unknown, null);
        if (eql(u8, name, "Script") or eql(u8, name, "sc") or eql(u8, name, "Script_Extensions") or eql(u8, name, "scx")) {
            for (tables.scripts, 0..) |s, i| if (eql(u8, s[0], v) or eql(u8, s[1], v)) return addRuns(gpa, out, &tables.script_runs, 0, @intCast(i));
        }
        return error.Unknown;
    }
    if (eql(u8, name, "Any")) return out.append(gpa, .{ 0, 0x10FFFF });
    if (eql(u8, name, "ASCII")) return out.append(gpa, .{ 0, 0x7F });
    if (eql(u8, name, "Assigned")) return addRuns(gpa, out, &tables.category_runs, ~(categoryMask("Cn").?), null);
    if (categoryMask(name)) |m| return addRuns(gpa, out, &tables.category_runs, m, null);
    return addEdges(gpa, out, property(name) orelse return error.Unknown);
}

pub fn eachCased(context: anytype, comptime f: fn (@TypeOf(context), u21) Allocator.Error!void) Allocator.Error!void {
    for ([_][]const tables.CaseRun{ &tables.upper_runs, &tables.lower_runs }) |runs| for (runs) |r| {
        var c: u32 = r[0];
        while (c <= r[1]) : (c += r[2]) try f(context, @intCast(c));
    };
}

pub const Form = enum { NFC, NFD, NFKC, NFKD };

fn decomposition(list: []const tables.Decomposition, c: u21) ?[]const u21 {
    var low: usize = 0;
    var high: usize = list.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (c < list[mid][0]) high = mid else if (c > list[mid][0]) low = mid + 1 else return list[mid][1];
    }
    return null;
}

fn combiningClass(c: u21) u21 {
    if (c < 0x300) return 0;
    var low: usize = 0;
    var high: usize = tables.combining.len;
    while (low < high) {
        const mid = (low + high) / 2;
        const r = tables.combining[mid];
        if (c < r[0]) high = mid else if (c > r[1]) low = mid + 1 else return r[2];
    }
    return 0;
}

fn compose(a: u21, b: u21) ?u21 {
    if (a >= 0x1100 and a < 0x1113 and b >= 0x1161 and b < 0x1176) return 0xAC00 + ((a - 0x1100) * 21 + (b - 0x1161)) * 28;
    if (a >= 0xAC00 and a < 0xD7A4 and (a - 0xAC00) % 28 == 0 and b > 0x11A7 and b < 0x11C3) return a + (b - 0x11A7);
    var low: usize = 0;
    var high: usize = tables.compositions.len;
    while (low < high) {
        const mid = (low + high) / 2;
        const r = tables.compositions[mid];
        if (a < r[0] or a == r[0] and b < r[1]) high = mid else if (a > r[0] or b > r[1]) low = mid + 1 else return r[2];
    }
    return null;
}

pub fn normalize(gpa: Allocator, text: String.Slice, form: Form) Allocator.Error!std.ArrayList(u16) {
    var points: std.ArrayList(u21) = .empty;
    defer points.deinit(gpa);
    const compatible = form == .NFKC or form == .NFKD;
    var i: usize = 0;
    while (i < text.len()) {
        const c, const n = text.codePointAt(i);
        i += n;
        if (c >= 0xAC00 and c < 0xD7A4) {
            const s = c - 0xAC00;
            try points.append(gpa, 0x1100 + s / 588);
            try points.append(gpa, 0x1161 + (s % 588) / 28);
            if (s % 28 != 0) try points.append(gpa, 0x11A7 + s % 28);
            continue;
        }
        const d = (if (compatible) decomposition(&tables.compatibility, c) else null) orelse decomposition(&tables.canonical, c);
        if (d) |list| try points.appendSlice(gpa, list) else try points.append(gpa, c);
    }
    const p = points.items;
    for (1..@max(1, p.len)) |k| {
        const class = combiningClass(p[k]);
        if (class == 0) continue;
        var j = k;
        while (j > 0 and combiningClass(p[j - 1]) > class) : (j -= 1) std.mem.swap(u21, &p[j], &p[j - 1]);
    }
    var count = p.len;
    if (form == .NFC or form == .NFKC) {
        var starter: ?usize = null;
        var last: u21 = 0;
        count = 0;
        for (p) |c| {
            const class = combiningClass(c);
            if (starter) |s| if (last == 0 and count == s + 1 or last < class and last != 0 or last == 0 and class == 0 and count == s + 1) if (compose(p[s], c)) |x| {
                p[s] = x;
                continue;
            };
            if (class == 0) starter = count;
            last = class;
            p[count] = c;
            count += 1;
        }
    }
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    for (p[0..count]) |c| try appendCodePoint(gpa, &out, c);
    return out;
}

test "case conversion and normalization" {
    const gpa = std.testing.allocator;
    var a = try convertCase(gpa, .{ .wide = std.unicode.utf8ToUtf16LeStringLiteral("straße ΑΣ") }, true);
    defer a.deinit(gpa);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("STRASSE ΑΣ"), a.items);
    var b = try convertCase(gpa, .{ .wide = std.unicode.utf8ToUtf16LeStringLiteral("ΑΣ Ж") }, false);
    defer b.deinit(gpa);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("ας ж"), b.items);
    var c = try normalize(gpa, .{ .wide = &.{ 'e', 0x301, 0x1100, 0x1161, 0x11A8 } }, .NFC);
    defer c.deinit(gpa);
    try std.testing.expectEqualSlices(u16, &.{ 0xE9, 0xAC01 }, c.items);
    var d = try normalize(gpa, .{ .wide = &.{0xE9} }, .NFD);
    defer d.deinit(gpa);
    try std.testing.expectEqualSlices(u16, &.{ 'e', 0x301 }, d.items);
}
