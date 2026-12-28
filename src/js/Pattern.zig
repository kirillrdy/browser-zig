const std = @import("std");
const Allocator = std.mem.Allocator;
const String = @import("string.zig").String;
const unicode = @import("unicode.zig");
const Range = unicode.Range;

const Pattern = @This();

pub const none = std.math.maxInt(u32);

instructions: []const Instruction,
sets: []const Set,
group_count: u32,
register_count: u32,
names: []const Name,
flags: Flags,
first: ?[4]u64 = null,
/// What the character after that can be, when every match has one.
second: ?[4]u64 = null,
/// All that `first` has, when that is little.
starts: []const u8 = &.{},
literal: []const u16 = &.{},

pub const Name = struct { text: []const u16, index: u32 };

pub const Flags = packed struct(u8) {
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    unicode: bool = false,
    unicode_sets: bool = false,
    sticky: bool = false,
    has_indices: bool = false,

    pub fn parse(text: String.Slice) ?Flags {
        var f: Flags = .{};
        for (0..text.len()) |i| {
            const bit: u3 = switch (text.at(i)) {
                'g' => 0,
                'i' => 1,
                'm' => 2,
                's' => 3,
                'u' => 4,
                'v' => 5,
                'y' => 6,
                'd' => 7,
                else => return null,
            };
            const mask = @as(u8, 1) << bit;
            const raw: u8 = @bitCast(f);
            if (raw & mask != 0) return null;
            f = @bitCast(raw | mask);
        }
        if (f.unicode and f.unicode_sets) return null;
        return f;
    }

    pub fn full(f: Flags) bool {
        return f.unicode or f.unicode_sets;
    }
};

const Op = enum(u8) {
    char,
    char_fold,
    any,
    any_line,
    set,
    set_not,
    split,
    split_lazy,
    jump,
    save,
    line_start,
    line_end,
    text_start,
    text_end,
    word,
    not_word,
    word_fold,
    not_word_fold,
    look_ahead,
    look_ahead_not,
    look_behind,
    look_behind_not,
    look_end,
    back_reference,
    back_reference_fold,
    counter_start,
    counter_loop,
    counter_loop_lazy,
    counter_next,
    reset,
    run,
    run_lazy,
    fail,
    match,
};

pub const Instruction = struct { op: Op, backward: bool = false, a: u32 = 0, b: u32 = 0 };

pub const Set = struct {
    low: [4]u64 = @splat(0),
    ranges: []const Range,

    fn contains(s: *const Set, c: u21) bool {
        if (c < 256) return s.low[c >> 6] >> @intCast(c & 63) & 1 == 1;
        return inRanges(s.ranges, c);
    }
};

fn inRanges(ranges: []const Range, c: u21) bool {
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (c < ranges[mid][0]) high = mid else if (c > ranges[mid][1]) low = mid + 1 else return true;
    }
    return false;
}

const Node = union(enum) {
    empty,
    char: struct { c: u21, fold: bool },
    any: bool,
    set: struct { index: u32 },
    sequence: []const Node,
    choice: []const Node,
    group: struct { node: *const Node, index: u32 },
    reference: struct { index: u32, fold: bool },
    named_reference: struct { name: []const u16, fold: bool },
    simple: Op,
    look: struct { node: *const Node, behind: bool, negative: bool },
    repeat: struct { node: *const Node, min: u32, max: u32, greedy: bool, first: u32, last: u32 },
};

pub const Error = error{ OutOfMemory, InvalidPattern };

const Parser = struct {
    arena: Allocator,
    text: String.Slice,
    i: usize = 0,
    flags: Flags,
    full: bool,
    groups: u32 = 1,
    total_groups: u32 = 1,
    has_names: bool = false,
    names: std.ArrayList(Name) = .empty,
    name_paths: std.ArrayList([]const [2]u32) = .empty,
    path: std.ArrayList([2]u32) = .empty,
    disjunctions: u32 = 0,
    sets: std.ArrayList(Set) = .empty,
    message: []const u8 = "Invalid regular expression",
    max_reference: u32 = 0,
    references: std.ArrayList([]const u16) = .empty,
    depth: u32 = 0,

    fn fail(p: *Parser, message: []const u8) Error {
        p.message = message;
        return error.InvalidPattern;
    }

    fn done(p: *const Parser) bool {
        return p.i >= p.text.len();
    }

    fn peek(p: *const Parser) u16 {
        return if (p.i < p.text.len()) p.text.at(p.i) else 0;
    }

    fn peekAt(p: *const Parser, n: usize) u16 {
        return if (p.i + n < p.text.len()) p.text.at(p.i + n) else 0;
    }

    fn take(p: *Parser, c: u16) bool {
        if (p.done() or p.text.at(p.i) != c) return false;
        p.i += 1;
        return true;
    }

    fn starts(p: *const Parser, text: []const u8) bool {
        for (text, 0..) |c, k| if (p.i + k >= p.text.len() or p.text.at(p.i + k) != c) return false;
        return true;
    }

    fn next(p: *Parser) u21 {
        if (p.full) {
            const c, const n = p.text.codePointAt(p.i);
            p.i += n;
            return c;
        }
        p.i += 1;
        return p.text.at(p.i - 1);
    }

    fn countGroups(p: *Parser) void {
        var i: usize = 0;
        var in_class = false;
        while (i < p.text.len()) : (i += 1) switch (p.text.at(i)) {
            '\\' => i += 1,
            '[' => in_class = true,
            ']' => in_class = false,
            '(' => if (!in_class) {
                const next_char = if (i + 1 < p.text.len()) p.text.at(i + 1) else 0;
                if (next_char != '?') p.total_groups += 1 else if (i + 3 < p.text.len() and p.text.at(i + 2) == '<' and p.text.at(i + 3) != '=' and p.text.at(i + 3) != '!') {
                    p.total_groups += 1;
                    p.has_names = true;
                }
            },
            else => {},
        };
    }

    fn box(p: *Parser, n: Node) Error!*const Node {
        const b = try p.arena.create(Node);
        b.* = n;
        return b;
    }

    fn disjunction(p: *Parser) Error!Node {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 500) return p.fail("Regular expression too large");
        var list: std.ArrayList(Node) = .empty;
        const id = p.disjunctions;
        p.disjunctions += 1;
        try p.path.append(p.arena, .{ id, 0 });
        try list.append(p.arena, try p.alternative());
        while (p.take('|')) {
            p.path.items[p.path.items.len - 1][1] += 1;
            try list.append(p.arena, try p.alternative());
        }
        _ = p.path.pop();
        return if (list.items.len == 1) list.items[0] else .{ .choice = list.items };
    }

    fn alternative(p: *Parser) Error!Node {
        var list: std.ArrayList(Node) = .empty;
        while (!p.done() and p.peek() != '|' and p.peek() != ')') try list.append(p.arena, try p.term());
        return if (list.items.len == 0) .empty else if (list.items.len == 1) list.items[0] else .{ .sequence = list.items };
    }

    fn term(p: *Parser) Error!Node {
        const first = p.groups;
        var quantifiable = true;
        const c = p.peek();
        const atom: Node = switch (c) {
            '^' => blk: {
                p.i += 1;
                quantifiable = false;
                break :blk .{ .simple = if (p.flags.multiline) .line_start else .text_start };
            },
            '$' => blk: {
                p.i += 1;
                quantifiable = false;
                break :blk .{ .simple = if (p.flags.multiline) .line_end else .text_end };
            },
            '(' => blk: {
                p.i += 1;
                if (!p.take('?')) break :blk try p.capture(null);
                if (p.take(':')) break :blk try p.closeGroup();
                if (p.take('=') or p.starts("!")) {
                    const negative = p.text.at(p.i - 1) != '=';
                    if (negative) p.i += 1;
                    quantifiable = !p.full;
                    break :blk .{ .look = .{ .node = try p.box(try p.closeGroup()), .behind = false, .negative = negative } };
                }
                if (p.starts("<=") or p.starts("<!")) {
                    const negative = p.peekAt(1) == '!';
                    p.i += 2;
                    quantifiable = false;
                    break :blk .{ .look = .{ .node = try p.box(try p.closeGroup()), .behind = true, .negative = negative } };
                }
                if (p.take('<')) break :blk try p.capture(try p.groupName());
                break :blk try p.modifiers();
            },
            '.' => blk: {
                p.i += 1;
                break :blk .{ .any = p.flags.dot_all };
            },
            '[' => try p.class(),
            '\\' => blk: {
                p.i += 1;
                if (p.done()) return p.fail("\\ at end of pattern");
                if (p.peek() == 'b' or p.peek() == 'B') {
                    quantifiable = false;
                    const negative = p.peek() == 'B';
                    p.i += 1;
                    const fold = p.flags.ignore_case and p.full;
                    break :blk .{ .simple = if (negative) (if (fold) .not_word_fold else .not_word) else if (fold) .word_fold else .word };
                }
                break :blk try p.atomEscape();
            },
            '*', '+', '?' => return p.fail("Nothing to repeat"),
            '{' => blk: {
                if (p.full) return p.fail("Nothing to repeat");
                const saved = p.i;
                if (try p.braces() != null) return p.fail("Nothing to repeat");
                p.i = saved + 1;
                break :blk p.literalNode('{');
            },
            '}', ']' => blk: {
                if (p.full) return p.fail("Lone quantifier brackets");
                p.i += 1;
                break :blk p.literalNode(c);
            },
            else => p.literalNode(p.next()),
        };
        const min: u32, const max: u32 = switch (p.peek()) {
            '*', '+', '?' => |q| blk: {
                p.i += 1;
                break :blk .{ @intFromBool(q == '+'), if (q == '?') 1 else none };
            },
            '{' => try p.braces() orelse {
                if (p.full) return p.fail("Incomplete quantifier");
                return atom;
            },
            else => return atom,
        };
        if (!quantifiable) return p.fail("Nothing to repeat");
        const greedy = !p.take('?');
        return .{ .repeat = .{ .node = try p.box(atom), .min = min, .max = max, .greedy = greedy, .first = first, .last = p.groups } };
    }

    fn literalNode(p: *const Parser, c: u21) Node {
        return .{ .char = .{ .c = c, .fold = p.flags.ignore_case and foldable(c) } };
    }

    fn number(p: *Parser) ?u32 {
        const start = p.i;
        var n: u32 = 0;
        while (p.peek() >= '0' and p.peek() <= '9') : (p.i += 1) n = @min(n *| 10 +| (p.peek() - '0'), none - 1);
        return if (p.i == start) null else n;
    }

    fn braces(p: *Parser) Error!?struct { u32, u32 } {
        const start = p.i;
        p.i += 1;
        const min = p.number() orelse {
            p.i = start;
            return null;
        };
        var max = min;
        if (p.take(',')) max = p.number() orelse none;
        if (!p.take('}')) {
            p.i = start;
            return null;
        }
        if (max < min) return p.fail("numbers out of order in {} quantifier");
        return .{ min, max };
    }

    fn closeGroup(p: *Parser) Error!Node {
        const n = try p.disjunction();
        if (!p.take(')')) return p.fail("Unterminated group");
        return n;
    }

    fn capture(p: *Parser, name: ?[]const u16) Error!Node {
        const index = p.groups;
        p.groups += 1;
        if (name) |text| {
            for (p.names.items, p.name_paths.items) |n, other| if (std.mem.eql(u16, n.text, text)) {
                const separate = outer: for (other) |a| {
                    for (p.path.items) |b| if (a[0] == b[0] and a[1] != b[1]) break :outer true;
                } else false;
                if (!separate) return p.fail("Duplicate capture group name");
            };
            try p.names.append(p.arena, .{ .text = text, .index = index });
            try p.name_paths.append(p.arena, try p.arena.dupe([2]u32, p.path.items));
        }
        return .{ .group = .{ .node = try p.box(try p.closeGroup()), .index = index } };
    }

    fn modifiers(p: *Parser) Error!Node {
        const saved = p.flags;
        var removing = false;
        var seen: [3]bool = @splat(false);
        var any = false;
        while (!p.take(':')) {
            if (p.done()) return p.fail("Invalid group");
            const c = p.peek();
            p.i += 1;
            if (c == '-') {
                if (removing) return p.fail("Invalid flags");
                removing = true;
                continue;
            }
            const k: usize = switch (c) {
                'i' => 0,
                'm' => 1,
                's' => 2,
                else => return p.fail("Invalid group"),
            };
            if (seen[k]) return p.fail("Repeated regular expression flag");
            seen[k] = true;
            any = true;
            switch (k) {
                0 => p.flags.ignore_case = !removing,
                1 => p.flags.multiline = !removing,
                else => p.flags.dot_all = !removing,
            }
        }
        if (!any) return p.fail("Invalid flags");
        defer p.flags = saved;
        return p.closeGroup();
    }

    fn groupName(p: *Parser) Error![]const u16 {
        var out: std.ArrayList(u16) = .empty;
        while (true) {
            if (p.done()) return p.fail("Invalid capture group name");
            var c, const n = p.text.codePointAt(p.i);
            p.i += n;
            if (c == '>') break;
            if (c == '\\') {
                if (!p.take('u')) return p.fail("Invalid Unicode escape");
                c = try p.unicodeEscape(true) orelse return p.fail("Invalid Unicode escape");
            }
            const edges = unicode.property(if (out.items.len == 0) "ID_Start" else "ID_Continue").?;
            if (c != '$' and c != '_' and !unicode.has(edges, c) and !(out.items.len > 0 and (c == 0x200C or c == 0x200D))) return p.fail("Invalid capture group name");
            if (c >= 0x10000) {
                try out.append(p.arena, @intCast(0xD800 + ((c - 0x10000) >> 10)));
                try out.append(p.arena, @intCast(0xDC00 + ((c - 0x10000) & 0x3FF)));
            } else try out.append(p.arena, @intCast(c));
        }
        if (out.items.len == 0) return p.fail("Invalid capture group name");
        return out.items;
    }

    fn hex(p: *Parser, count: usize) ?u21 {
        var v: u21 = 0;
        for (0..count) |k| {
            const c = p.peekAt(k);
            if (c > 0x7F) return null;
            v = v * 16 + (std.fmt.charToDigit(@intCast(c), 16) catch return null);
        }
        p.i += count;
        return v;
    }

    fn unicodeEscape(p: *Parser, full: bool) Error!?u21 {
        if (full and p.take('{')) {
            var v: u32 = 0;
            var any = false;
            while (!p.take('}')) {
                const c = p.peek();
                if (p.done() or c > 0x7F) return p.fail("Invalid Unicode escape");
                v = v * 16 + (std.fmt.charToDigit(@intCast(c), 16) catch return p.fail("Invalid Unicode escape"));
                if (v > 0x10FFFF) return p.fail("Invalid Unicode escape");
                p.i += 1;
                any = true;
            }
            if (!any) return p.fail("Invalid Unicode escape");
            return @intCast(v);
        }
        const a = p.hex(4) orelse return null;
        if (full and a >= 0xD800 and a < 0xDC00 and p.starts("\\u")) {
            const saved = p.i;
            p.i += 2;
            if (p.hex(4)) |b| if (b >= 0xDC00 and b < 0xE000) return 0x10000 + ((a - 0xD800) << 10) + (b - 0xDC00);
            p.i = saved;
        }
        return a;
    }

    fn atomEscape(p: *Parser) Error!Node {
        const c = p.peek();
        if (c >= '1' and c <= '9') {
            const saved = p.i;
            const n = p.number().?;
            if (p.full or n < p.total_groups) {
                if (n >= p.total_groups) return p.fail("Invalid escape");
                return .{ .reference = .{ .index = n, .fold = p.flags.ignore_case } };
            }
            p.i = saved;
        }
        if (c == 'k' and (p.full or p.has_names)) {
            p.i += 1;
            if (!p.take('<')) return p.fail("Invalid named reference");
            const name = try p.groupName();
            try p.references.append(p.arena, name);
            return .{ .named_reference = .{ .name = name, .fold = p.flags.ignore_case } };
        }
        var builder: Builder = .{ .p = p };
        if (try p.classEscape(&builder)) return p.finishSet(&builder, false);
        return p.literalNode(try p.characterEscape(false));
    }

    fn characterEscape(p: *Parser, in_class: bool) Error!u21 {
        const c = p.next();
        switch (c) {
            't' => return '\t',
            'n' => return '\n',
            'v' => return 0x0B,
            'f' => return 0x0C,
            'r' => return '\r',
            'b' => if (in_class) return 8,
            '-' => if (in_class and p.full) return '-',
            'c' => {
                const x = p.peek();
                if (x < 0x80 and std.ascii.isAlphabetic(@intCast(x)) or in_class and !p.full and x < 0x80 and (std.ascii.isDigit(@intCast(x)) or x == '_')) {
                    p.i += 1;
                    return x % 32;
                }
                if (p.full) return p.fail("Invalid unicode escape");
                p.i -= 1;
                return '\\';
            },
            '0'...'7' => {
                if (c == '0' and !(p.peek() >= '0' and p.peek() <= '9')) return 0;
                if (p.full) return p.fail("Invalid decimal escape");
                var v: u21 = c - '0';
                if (p.peek() >= '0' and p.peek() <= '7') {
                    v = v * 8 + (p.peek() - '0');
                    p.i += 1;
                    if (v < 32 and p.peek() >= '0' and p.peek() <= '7') {
                        v = v * 8 + (p.peek() - '0');
                        p.i += 1;
                    }
                }
                return v;
            },
            'x' => {
                if (p.hex(2)) |v| return v;
                if (p.full) return p.fail("Invalid escape");
                return 'x';
            },
            'u' => {
                if (try p.unicodeEscape(p.full)) |v| return v;
                if (p.full) return p.fail("Invalid Unicode escape");
                return 'u';
            },
            else => {},
        }
        if (p.full) {
            if (c < 0x80 and std.mem.findScalar(u8, "^$\\.*+?()[]{}|/", @intCast(c)) != null) return c;
            if (in_class and p.flags.unicode_sets and c < 0x80 and std.mem.findScalar(u8, "&-!#%,:;<=>@`~", @intCast(c)) != null) return c;
            return p.fail("Invalid escape");
        }
        if (c == 'k' and p.has_names) return p.fail("Invalid named reference");
        return c;
    }

    fn classEscape(p: *Parser, out: *Builder) Error!bool {
        const c = p.peek();
        switch (c) {
            'd' => try out.add('0', '9'),
            'D' => try out.addInverse(&.{.{ '0', '9' }}),
            's' => for (spaces) |r| try out.add(r[0], r[1]),
            'S' => try out.addInverse(&spaces),
            'w', 'W' => {
                var words: Builder = .{ .p = p };
                for (word_ranges) |r| try words.add(r[0], r[1]);
                if (p.flags.ignore_case and p.full) try words.close();
                const list = try words.normalized();
                if (c == 'w') {
                    for (list) |r| try out.add(r[0], r[1]);
                } else try out.addInverse(list);
            },
            'p', 'P' => {
                if (!p.full) return false;
                p.i += 1;
                if (!p.take('{')) return p.fail("Invalid property name");
                var name: std.ArrayList(u8) = .empty;
                var equals: ?usize = null;
                while (!p.take('}')) {
                    const x = p.peek();
                    if (p.done() or x > 0x7F) return p.fail("Invalid property name");
                    if (x == '=' and equals == null) equals = name.items.len;
                    try name.append(p.arena, @intCast(x));
                    p.i += 1;
                }
                var list: std.ArrayList(Range) = .empty;
                const text = name.items;
                (if (equals) |e| unicode.addProperty(p.arena, &list, text[0..e], text[e + 1 ..]) else unicode.addProperty(p.arena, &list, text, null)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unknown => return p.fail("Invalid property name"),
                };
                if (c == 'p') {
                    for (list.items) |r| try out.add(r[0], r[1]);
                } else if (p.flags.ignore_case and p.flags.unicode_sets) {
                    var folded: Builder = .{ .p = p, .ranges = list };
                    try folded.close();
                    try out.addInverse(try folded.normalized());
                } else try out.addInverse(list.items);
                return true;
            },
            else => return false,
        }
        p.i += 1;
        return true;
    }

    fn class(p: *Parser) Error!Node {
        p.i += 1;
        const negated = p.take('^');
        var b: Builder = .{ .p = p };
        if (p.flags.unicode_sets) {
            try p.classSet(&b);
            if (negated and b.strings.items.len > 0) return p.fail("Negated character class may contain strings");
            return p.finishSet(&b, negated);
        }
        while (!p.take(']')) {
            if (p.done()) return p.fail("Unterminated character class");
            const from = try p.classAtom(&b);
            if (p.peek() != '-' or p.peekAt(1) == ']' or p.i + 1 >= p.text.len()) {
                if (from) |c| try b.add(c, c);
                continue;
            }
            p.i += 1;
            const to = try p.classAtom(&b);
            if (from != null and to != null) {
                if (from.? > to.?) return p.fail("Range out of order in character class");
                try b.add(from.?, to.?);
                continue;
            }
            if (p.full) return p.fail("Invalid character class");
            if (from) |c| try b.add(c, c);
            if (to) |c| try b.add(c, c);
            try b.add('-', '-');
        }
        return p.finishSet(&b, negated);
    }

    fn classAtom(p: *Parser, b: *Builder) Error!?u21 {
        if (!p.take('\\')) return p.next();
        if (p.done()) return p.fail("\\ at end of pattern");
        if (try p.classEscape(b)) return null;
        return try p.characterEscape(true);
    }

    fn setOperand(p: *Parser, b: *Builder) Error!?u21 {
        if (p.take('[')) {
            const negated = p.take('^');
            var inner: Builder = .{ .p = p };
            try p.classSet(&inner);
            if (negated and inner.strings.items.len > 0) return p.fail("Negated character class may contain strings");
            if (p.flags.ignore_case) try inner.close();
            const list = try inner.normalized();
            if (negated) try b.addInverse(list) else for (list) |r| try b.add(r[0], r[1]);
            try b.strings.appendSlice(p.arena, inner.strings.items);
            return null;
        }
        if (p.starts("\\q{")) {
            p.i += 3;
            var current: std.ArrayList(u21) = .empty;
            while (true) {
                if (p.done()) return p.fail("Invalid escape");
                const end = p.peek() == '}';
                if (end or p.peek() == '|') {
                    p.i += 1;
                    if (current.items.len == 1) try b.add(current.items[0], current.items[0]) else try b.strings.append(p.arena, current.items);
                    current = .empty;
                    if (end) return null;
                    continue;
                }
                try current.append(p.arena, if (p.take('\\')) try p.characterEscape(true) else p.next());
            }
        }
        if (p.take('\\')) {
            if (p.done()) return p.fail("\\ at end of pattern");
            if (try p.classEscape(b)) return null;
            return try p.characterEscape(true);
        }
        const c = p.next();
        if (c < 0x80) {
            if (std.mem.findScalar(u8, "()[]{}/-|", @intCast(c)) != null) return p.fail("Invalid character in character class");
            if (p.peek() == c and std.mem.findScalar(u8, "&!#$%*+,.:;<=>?@^`~", @intCast(c)) != null) return p.fail("Invalid set operation in character class");
        }
        return c;
    }

    fn classSet(p: *Parser, b: *Builder) Error!void {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 200) return p.fail("Regular expression too large");
        var first = true;
        while (!p.take(']')) {
            if (p.done()) return p.fail("Unterminated character class");
            if (!first and (p.starts("--") or p.starts("&&"))) {
                const subtract = p.peek() == '-';
                while (!p.take(']')) {
                    if (!p.starts(if (subtract) "--" else "&&")) return p.fail("Invalid set operation in character class");
                    p.i += 2;
                    if (p.done() or !subtract and p.peek() == '&') return p.fail("Invalid character in character class");
                    var other: Builder = .{ .p = p };
                    if (try p.setOperand(&other)) |c| try other.add(c, c);
                    if (p.flags.ignore_case) {
                        try b.close();
                        try other.close();
                    }
                    try b.combine(&other, subtract);
                }
                return;
            }
            const from = try p.setOperand(b);
            if (from != null and p.peek() == '-' and p.peekAt(1) != '-') {
                p.i += 1;
                const to = try p.setOperand(b) orelse return p.fail("Invalid character class");
                if (from.? > to) return p.fail("Range out of order in character class");
                try b.add(from.?, to);
                first = false;
                if (p.starts("--") or p.starts("&&")) return p.fail("Invalid set operation in character class");
                continue;
            }
            if (from) |c| try b.add(c, c);
            first = false;
        }
    }

    fn finishSet(p: *Parser, b: *Builder, negated: bool) Error!Node {
        if (p.flags.ignore_case) try b.close();
        var list = try b.normalized();
        if (negated) {
            var inverse: Builder = .{ .p = p };
            try inverse.addInverse(list);
            list = try inverse.normalized();
        }
        var set: Set = .{ .ranges = list };
        for (list) |r| {
            var c: u32 = r[0];
            while (c <= r[1] and c < 256) : (c += 1) set.low[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
        }
        const index: u32 = @intCast(p.sets.items.len);
        try p.sets.append(p.arena, set);
        const node: Node = .{ .set = .{ .index = index } };
        if (b.strings.items.len == 0) return node;
        const strings = b.strings.items;
        std.mem.sort([]const u21, strings, {}, struct {
            fn longer(_: void, x: []const u21, y: []const u21) bool {
                return x.len > y.len;
            }
        }.longer);
        var choices: std.ArrayList(Node) = .empty;
        var placed = false;
        for (strings) |s| {
            if (s.len == 0 and !placed) {
                try choices.append(p.arena, node);
                placed = true;
            }
            const sequence = try p.arena.alloc(Node, s.len);
            for (s, sequence) |c, *n| n.* = p.literalNode(c);
            try choices.append(p.arena, .{ .sequence = sequence });
        }
        if (!placed) try choices.append(p.arena, node);
        return .{ .choice = choices.items };
    }
};

const spaces = [_]Range{ .{ 9, 13 }, .{ 32, 32 }, .{ 0xA0, 0xA0 }, .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200A }, .{ 0x2028, 0x2029 }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F }, .{ 0x3000, 0x3000 }, .{ 0xFEFF, 0xFEFF } };
const word_ranges = [_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };

fn foldable(c: u21) bool {
    return unicode.simpleUpper(c) != c or unicode.simpleLower(c) != c;
}

const Builder = struct {
    p: *Parser,
    ranges: std.ArrayList(Range) = .empty,
    strings: std.ArrayList([]const u21) = .empty,

    fn add(b: *Builder, from: u21, to: u21) Error!void {
        try b.ranges.append(b.p.arena, .{ from, to });
    }

    fn addInverse(b: *Builder, sorted: []const Range) Error!void {
        var at: u32 = 0;
        for (sorted) |r| {
            if (r[0] > at) try b.add(@intCast(at), r[0] - 1);
            at = @max(at, @as(u32, r[1]) + 1);
        }
        if (at <= 0x10FFFF) try b.add(@intCast(at), 0x10FFFF);
    }

    fn normalized(b: *Builder) Error![]const Range {
        const items = b.ranges.items;
        std.mem.sort(Range, items, {}, struct {
            fn less(_: void, x: Range, y: Range) bool {
                return x[0] < y[0];
            }
        }.less);
        var n: usize = 0;
        for (items) |r| {
            if (n > 0 and r[0] <= @as(u32, items[n - 1][1]) + 1) {
                items[n - 1][1] = @max(items[n - 1][1], r[1]);
            } else {
                items[n] = r;
                n += 1;
            }
        }
        b.ranges.shrinkRetainingCapacity(n);
        return b.ranges.items;
    }

    fn close(b: *Builder) Error!void {
        const Context = struct { set: []const Range, out: *Builder, full: bool, wanted: *std.AutoHashMapUnmanaged(u21, void) };
        var wanted: std.AutoHashMapUnmanaged(u21, void) = .empty;
        const list = try b.p.arena.dupe(Range, try b.normalized());
        const context: Context = .{ .set = list, .out = b, .full = b.p.full, .wanted = &wanted };
        try unicode.eachCased(context, struct {
            fn f(x: Context, c: u21) Allocator.Error!void {
                if (inRanges(x.set, c)) try x.wanted.put(x.out.p.arena, unicode.canonicalize(c, x.full), {});
            }
        }.f);
        try unicode.eachCased(context, struct {
            fn f(x: Context, c: u21) Allocator.Error!void {
                if (x.wanted.contains(unicode.canonicalize(c, x.full))) try x.out.ranges.append(x.out.p.arena, .{ c, c });
            }
        }.f);
    }

    fn combine(b: *Builder, other: *Builder, subtract: bool) Error!void {
        const a_list = try b.p.arena.dupe(Range, try b.normalized());
        var o_list = try other.normalized();
        if (subtract) {
            var inverse: Builder = .{ .p = b.p };
            try inverse.addInverse(o_list);
            o_list = try inverse.normalized();
        }
        b.ranges = .empty;
        var i: usize = 0;
        var j: usize = 0;
        while (i < a_list.len and j < o_list.len) {
            const from = @max(a_list[i][0], o_list[j][0]);
            const to = @min(a_list[i][1], o_list[j][1]);
            if (from <= to) try b.add(from, to);
            if (a_list[i][1] < o_list[j][1]) i += 1 else j += 1;
        }
        var kept: std.ArrayList([]const u21) = .empty;
        for (b.strings.items) |s| {
            const found = for (other.strings.items) |t| {
                if (std.mem.eql(u21, s, t)) break true;
            } else false;
            if (found != subtract) try kept.append(b.p.arena, s);
        }
        b.strings = kept;
    }
};

const Compiler = struct {
    arena: Allocator,
    out: std.ArrayList(Instruction) = .empty,
    registers: u32,
    names: []const Name,

    fn emit(c: *Compiler, i: Instruction) Error!u32 {
        if (c.out.items.len > 1 << 20) return error.InvalidPattern;
        try c.out.append(c.arena, i);
        return @intCast(c.out.items.len - 1);
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.out.items.len);
    }

    fn compile(c: *Compiler, n: *const Node, backward: bool) Error!void {
        switch (n.*) {
            .empty => {},
            .char => |x| _ = try c.emit(.{ .op = if (x.fold) .char_fold else .char, .a = x.c, .backward = backward }),
            .any => |all| _ = try c.emit(.{ .op = if (all) .any else .any_line, .backward = backward }),
            .set => |s| _ = try c.emit(.{ .op = .set, .a = s.index, .backward = backward }),
            .sequence => |list| if (backward) {
                var i = list.len;
                while (i > 0) {
                    i -= 1;
                    try c.compile(&list[i], true);
                }
            } else for (list) |*x| try c.compile(x, false),
            .choice => |list| {
                var ends: std.ArrayList(u32) = .empty;
                for (list, 0..) |*x, i| {
                    if (i + 1 == list.len) {
                        try c.compile(x, backward);
                        break;
                    }
                    const split = try c.emit(.{ .op = .split });
                    try c.compile(x, backward);
                    try ends.append(c.arena, try c.emit(.{ .op = .jump }));
                    c.out.items[split].a = c.here();
                }
                for (ends.items) |e| c.out.items[e].a = c.here();
            },
            .group => |g| {
                _ = try c.emit(.{ .op = .save, .a = g.index * 2 + @intFromBool(backward) });
                try c.compile(g.node, backward);
                _ = try c.emit(.{ .op = .save, .a = g.index * 2 + @intFromBool(!backward) });
            },
            .reference => |r| _ = try c.emit(.{ .op = if (r.fold) .back_reference_fold else .back_reference, .a = r.index, .backward = backward }),
            .named_reference => |r| for (c.names) |name| if (std.mem.eql(u16, name.text, r.name)) {
                _ = try c.emit(.{ .op = if (r.fold) .back_reference_fold else .back_reference, .a = name.index, .backward = backward });
            },
            .simple => |op| _ = try c.emit(.{ .op = op }),
            .look => |l| {
                const at = try c.emit(.{ .op = if (l.behind) (if (l.negative) .look_behind_not else .look_behind) else if (l.negative) .look_ahead_not else .look_ahead });
                try c.compile(l.node, l.behind);
                _ = try c.emit(.{ .op = .look_end });
                c.out.items[at].a = c.here();
            },
            .repeat => |r| {
                if (r.max == 0) return;
                switch (r.node.*) {
                    .char, .any, .set => {
                        _ = try c.emit(.{ .op = if (r.greedy) .run else .run_lazy, .a = r.min, .b = r.max, .backward = backward });
                        return c.compile(r.node, backward);
                    },
                    else => {},
                }
                if (r.min == 0 and r.max == 1) {
                    const split = try c.emit(.{ .op = if (r.greedy) .split else .split_lazy });
                    if (r.last > r.first) _ = try c.emit(.{ .op = .reset, .a = r.first * 2, .b = r.last * 2 });
                    const counter = c.registers;
                    c.registers += 2;
                    _ = try c.emit(.{ .op = .counter_start, .a = counter });
                    try c.compile(r.node, backward);
                    _ = try c.emit(.{ .op = .counter_next, .a = counter, .b = none });
                    c.out.items[split].a = c.here();
                    return;
                }
                const counter = c.registers;
                c.registers += 2;
                _ = try c.emit(.{ .op = .counter_start, .a = counter });
                const loop = try c.emit(.{ .op = if (r.greedy) .counter_loop else .counter_loop_lazy, .a = counter });
                _ = try c.emit(.{ .op = .fail, .a = r.min, .b = r.max });
                if (r.last > r.first) _ = try c.emit(.{ .op = .reset, .a = r.first * 2, .b = r.last * 2 });
                try c.compile(r.node, backward);
                _ = try c.emit(.{ .op = .counter_next, .a = counter, .b = loop });
                c.out.items[loop].b = c.here();
            },
        }
    }
};

pub const Diagnostics = struct { message: []const u8 = "Invalid regular expression" };

pub fn compile(arena: Allocator, scratch: Allocator, text: String.Slice, flags: Flags, diagnostics: *Diagnostics) Error!Pattern {
    var p: Parser = .{ .arena = scratch, .text = text, .flags = flags, .full = flags.full() };
    errdefer diagnostics.message = p.message;
    p.countGroups();
    const node = try p.disjunction();
    if (!p.done()) return p.fail("Unmatched ')'");
    for (p.references.items) |r| {
        const known = for (p.names.items) |n| {
            if (std.mem.eql(u16, n.text, r)) break true;
        } else false;
        if (!known) return p.fail("Invalid named capture referenced");
    }
    var c: Compiler = .{ .arena = scratch, .registers = p.groups * 2, .names = p.names.items };
    try c.compile(&node, false);
    _ = try c.emit(.{ .op = .match });
    const sets = try arena.alloc(Set, p.sets.items.len);
    for (p.sets.items, sets) |s, *o| o.* = .{ .low = s.low, .ranges = try arena.dupe(Range, s.ranges) };
    const names = try arena.alloc(Name, p.names.items.len);
    for (p.names.items, names) |n, *o| o.* = .{ .text = try arena.dupe(u16, n.text), .index = n.index };
    var result: Pattern = .{
        .instructions = try arena.dupe(Instruction, c.out.items),
        .sets = sets,
        .group_count = p.groups,
        .register_count = c.registers,
        .names = names,
        .flags = flags,
    };
    var first: [4]u64 = @splat(0);
    if (result.collectFirst(0, 0, &first, 0)) result.first = first;
    var second: [4]u64 = @splat(0);
    if (result.first != null and result.collectFirst(0, 1, &second, 0)) result.second = second;
    var starts: std.ArrayList(u8) = .empty;
    if (result.first) |set| for (0..256) |unit| if (has(&set, unit)) try starts.append(scratch, @intCast(unit));
    if (starts.items.len <= most_starts and std.mem.findScalar(u8, starts.items, 255) == null) result.starts = try arena.dupe(u8, starts.items);
    var literal: std.ArrayList(u16) = .empty;
    for (result.instructions) |i| {
        if (i.op != .char or i.a > 0xFFFF or flags.full() and i.a >= 0xD800) break;
        try literal.append(scratch, @intCast(i.a));
    }
    if (literal.items.len > 0) result.literal = try arena.dupe(u16, literal.items);
    return result;
}

const most_starts = 3;

fn has(set: *const [4]u64, c: usize) bool {
    return set[c >> 6] >> @intCast(c & 63) & 1 == 1;
}

/// Adds what a match can have after its first `skipped` characters. False if there is no telling.
fn collectFirst(p: *const Pattern, start: u32, skipped: u32, out: *[4]u64, depth: u32) bool {
    if (depth > 40) return false;
    var left = skipped;
    var pc = start;
    while (true) {
        const i = p.instructions[pc];
        if (left > 0) switch (i.op) {
            .char, .char_fold, .set, .any, .any_line => {
                if (p.flags.full()) return false;
                left -= 1;
                pc += 1;
                continue;
            },
            .run, .run_lazy, .counter_loop, .counter_loop_lazy, .counter_start => return false,
            else => {},
        };
        switch (i.op) {
            .char => {
                setBit(out, i.a);
                return true;
            },
            .char_fold => {
                if (i.a >= 0x80 or i.a == 'k' or i.a == 'K' or i.a == 's' or i.a == 'S') {
                    for (0..256) |c| if (unicode.canonicalize(@intCast(c), p.flags.full()) == unicode.canonicalize(@intCast(i.a), p.flags.full())) setBit(out, @intCast(c));
                    setBit(out, 256);
                } else {
                    setBit(out, std.ascii.toLower(@intCast(i.a)));
                    setBit(out, std.ascii.toUpper(@intCast(i.a)));
                }
                return true;
            },
            .set => {
                for (out, p.sets[i.a].low) |*o, l| o.* |= l;
                setBit(out, 256);
                return true;
            },
            .save, .reset, .counter_start => pc += 1,
            .jump => pc = i.a,
            .split, .split_lazy => {
                if (!p.collectFirst(pc + 1, left, out, depth + 1)) return false;
                pc = i.a;
            },
            .counter_loop, .counter_loop_lazy => {
                if (p.instructions[pc + 1].a == 0) if (!p.collectFirst(i.b, left, out, depth + 1)) return false;
                pc += 2;
            },
            .run, .run_lazy => {
                if (i.a == 0) if (!p.collectFirst(pc + 2, left, out, depth + 1)) return false;
                pc += 1;
            },
            .word, .word_fold, .not_word, .not_word_fold, .line_start => pc += 1,
            else => return false,
        }
    }
}

fn setBit(out: *[4]u64, c: u32) void {
    if (c < 256) out[c >> 6] |= @as(u64, 1) << @intCast(c & 63) else out[255 >> 6] |= @as(u64, 1) << 63;
}

const Entry = struct { pc: u32, position: u32, extra: u32 };
const restore_flag: u32 = 1 << 31;
const run_flag: u32 = 1 << 30;

pub const Scratch = struct {
    stack: std.ArrayList(Entry) = .empty,
    registers: std.ArrayList(u32) = .empty,
    stopped: *const bool = &never,

    const never = false;

    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        s.stack.deinit(gpa);
        s.registers.deinit(gpa);
    }
};

pub const ExecError = error{ OutOfMemory, TooComplex, Terminated };

pub fn exec(p: *const Pattern, gpa: Allocator, scratch: *Scratch, text: String.Slice, start: usize, sticky: bool) ExecError!?[]const u32 {
    scratch.stack.clearRetainingCapacity();
    try scratch.registers.resize(gpa, p.register_count);
    return switch (text) {
        .narrow => |t| Matcher(u8).exec(p, gpa, scratch, t, start, sticky),
        .wide => |t| Matcher(u16).exec(p, gpa, scratch, t, start, sticky),
    };
}

fn Matcher(comptime C: type) type {
    return struct {
        p: *const Pattern,
        text: []const C,
        gpa: Allocator,
        stack: *std.ArrayList(Entry),
        registers: []u32,
        full: bool,
        stopped: *const bool,

        const M = @This();

        fn exec(p: *const Pattern, gpa: Allocator, scratch: *Scratch, text: []const C, start: usize, sticky: bool) ExecError!?[]const u32 {
            var m: M = .{ .p = p, .text = text, .gpa = gpa, .stack = &scratch.stack, .registers = scratch.registers.items, .full = p.flags.full() and C == u16, .stopped = scratch.stopped };
            var i = start;
            while (true) {
                if (!sticky) i = m.candidate(i) orelse return null;
                @memset(m.registers, none);
                m.stack.clearRetainingCapacity();
                if (try m.run(0, @intCast(i))) |end| {
                    m.registers[0] = @intCast(i);
                    m.registers[1] = end;
                    return m.registers[0 .. p.group_count * 2];
                }
                if (sticky) return null;
                i += 1;
                if (m.full and i < text.len and i > 0 and isLow(text[i]) and isHigh(text[i - 1])) i += 1;
                if (i > text.len) return null;
                if (p.instructions[0].op == .text_start) return null;
            }
        }

        fn candidate(m: *const M, from: usize) ?usize {
            var i = from;
            if (i > m.text.len) return null;
            const literal = m.p.literal;
            if (literal.len > 0) {
                if (C == u8 and literal[0] > 0xFF) return null;
                while (std.mem.findScalarPos(C, m.text, i, @intCast(literal[0]))) |at| {
                    if (m.text.len - at < literal.len) return null;
                    for (literal[1..], m.text[at + 1 ..][0 .. literal.len - 1]) |a, b| {
                        if (a != b) break;
                    } else return at;
                    i = at + 1;
                }
                return null;
            }
            const first = m.p.first orelse return i;
            while (m.nextStart(&first, i)) |at| : (i = at + 1) {
                const second = m.p.second orelse return at;
                if (at + 1 >= m.text.len) return null;
                if (has(&second, @min(m.text[at + 1], 255))) return at;
            }
            return null;
        }

        fn nextStart(m: *const M, first: *const [4]u64, from: usize) ?usize {
            var i = from;
            const starts = m.p.starts;
            if (starts.len > 0) {
                const Block = @Vector(16, C);
                while (i + 16 <= m.text.len) : (i += 16) {
                    const block: Block = m.text[i..][0..16].*;
                    var found: u16 = 0;
                    for (starts) |c| found |= @bitCast(block == @as(Block, @splat(c)));
                    if (found != 0) return i + @ctz(found);
                }
            }
            while (i < m.text.len) : (i += 1) if (has(first, @min(m.text[i], 255))) return i;
            return null;
        }

        fn isHigh(c: C) bool {
            if (C == u8) return false;
            return c >= 0xD800 and c < 0xDC00;
        }

        fn isLow(c: C) bool {
            if (C == u8) return false;
            return c >= 0xDC00 and c < 0xE000;
        }

        fn isWord(m: *const M, i: u32, fold: bool) bool {
            if (i >= m.text.len) return false;
            const c = m.text[i];
            if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_';
            return fold and (c == 0x17F or c == 0x212A);
        }

        fn atWord(m: *const M, i: u32, fold: bool) bool {
            return (i > 0 and m.isWord(i - 1, fold)) != m.isWord(i, fold);
        }

        fn isLine(c: C) bool {
            if (c == '\n' or c == '\r') return true;
            return if (C == u16) c == 0x2028 or c == 0x2029 else false;
        }

        inline fn step(m: *const M, i: Instruction, position: u32) ?u32 {
            var c: u21 = undefined;
            var after: u32 = undefined;
            if (!i.backward) {
                if (position >= m.text.len) return null;
                c = m.text[position];
                after = position + 1;
                if (C == u16) if (m.full and isHigh(@intCast(c)) and after < m.text.len and isLow(m.text[after])) {
                    c = 0x10000 + ((c - 0xD800) << 10) + (m.text[after] - 0xDC00);
                    after += 1;
                };
            } else {
                if (position == 0) return null;
                after = position - 1;
                c = m.text[after];
                if (C == u16) if (m.full and isLow(@intCast(c)) and after > 0 and isHigh(m.text[after - 1])) {
                    after -= 1;
                    c = 0x10000 + ((@as(u21, m.text[after]) - 0xD800) << 10) + (c - 0xDC00);
                };
            }
            const ok = switch (i.op) {
                .char => c == i.a,
                .char_fold => c == i.a or unicode.canonicalize(c, m.p.flags.full()) == unicode.canonicalize(@intCast(i.a), m.p.flags.full()),
                .any => true,
                .any_line => !(c == '\n' or c == '\r' or c == 0x2028 or c == 0x2029),
                .set => m.p.sets[i.a].contains(c),
                else => unreachable,
            };
            return if (ok) after else null;
        }

        fn write(m: *M, r: u32, v: u32) ExecError!void {
            try m.stack.append(m.gpa, .{ .pc = restore_flag, .position = m.registers[r], .extra = r });
            m.registers[r] = v;
        }

        fn push(m: *M, pc: u32, position: u32) ExecError!void {
            if (m.stack.items.len > 1 << 25) return error.TooComplex;
            try m.stack.append(m.gpa, .{ .pc = pc, .position = position, .extra = 0 });
        }

        fn reference(m: *const M, i: Instruction, position: u32) ?u32 {
            const from = m.registers[i.a * 2];
            const to = m.registers[i.a * 2 + 1];
            if (from == none or to == none) return position;
            const len = to - from;
            if (i.backward) {
                if (position < len) return null;
            } else if (position + len > m.text.len) return null;
            const other = if (i.backward) position - len else position;
            const a = m.text[from..to];
            const b = m.text[other..][0..len];
            if (i.op == .back_reference) {
                if (!std.mem.eql(C, a, b)) return null;
            } else for (a, b) |x, y| if (unicode.canonicalize(x, m.p.flags.full()) != unicode.canonicalize(y, m.p.flags.full())) return null;
            return if (i.backward) other else position + len;
        }

        fn run(m: *M, start: u32, at: u32) ExecError!?u32 {
            const base = m.stack.items.len;
            const instructions = m.p.instructions.ptr;
            var pc = start;
            var position = at;
            while (true) {
                const i = instructions[pc];
                const ok = switch (i.op) {
                    .char, .char_fold, .any, .any_line, .set => blk: {
                        position = m.step(i, position) orelse break :blk false;
                        pc += 1;
                        break :blk true;
                    },
                    .split => blk: {
                        try m.push(i.a, position);
                        pc += 1;
                        break :blk true;
                    },
                    .split_lazy => blk: {
                        try m.push(pc + 1, position);
                        pc = i.a;
                        break :blk true;
                    },
                    .jump => blk: {
                        pc = i.a;
                        break :blk true;
                    },
                    .save => blk: {
                        try m.write(i.a, position);
                        pc += 1;
                        break :blk true;
                    },
                    .reset => blk: {
                        for (i.a..i.b) |r| if (m.registers[r] != none) try m.write(@intCast(r), none);
                        pc += 1;
                        break :blk true;
                    },
                    .text_start, .text_end, .line_start, .line_end, .word, .not_word, .word_fold, .not_word_fold => blk: {
                        pc += 1;
                        break :blk switch (i.op) {
                            .text_start => position == 0,
                            .text_end => position == m.text.len,
                            .line_start => position == 0 or isLine(m.text[position - 1]),
                            .line_end => position == m.text.len or isLine(m.text[position]),
                            .word => m.atWord(position, false),
                            .not_word => !m.atWord(position, false),
                            .word_fold => m.atWord(position, true),
                            else => !m.atWord(position, true),
                        };
                    },
                    .back_reference, .back_reference_fold => blk: {
                        position = m.reference(i, position) orelse break :blk false;
                        pc += 1;
                        break :blk true;
                    },
                    .look_ahead, .look_behind => blk: {
                        if (try m.run(pc + 1, position) == null) break :blk false;
                        pc = i.a;
                        break :blk true;
                    },
                    .look_ahead_not, .look_behind_not => blk: {
                        const mark = m.stack.items.len;
                        if (try m.run(pc + 1, position) != null) {
                            m.unwind(mark);
                            break :blk false;
                        }
                        pc = i.a;
                        break :blk true;
                    },
                    .look_end, .match => {
                        if (i.op == .look_end) {
                            var n = base;
                            for (m.stack.items[base..]) |e| if (e.pc == restore_flag) {
                                m.stack.items[n] = e;
                                n += 1;
                            };
                            m.stack.shrinkRetainingCapacity(n);
                        }
                        return position;
                    },
                    .counter_start => blk: {
                        try m.write(i.a, 0);
                        try m.write(i.a + 1, position);
                        pc += 1;
                        break :blk true;
                    },
                    .counter_loop, .counter_loop_lazy => blk: {
                        const n = m.registers[i.a];
                        const limits = instructions[pc + 1];
                        if (n < limits.a) pc += 2 else if (n >= limits.b) {
                            pc = i.b;
                            break :blk true;
                        } else if (i.op == .counter_loop) {
                            try m.push(i.b, position);
                            pc += 2;
                        } else {
                            try m.stack.append(m.gpa, .{ .pc = pc + 2, .position = position, .extra = i.a + 2 });
                            pc = i.b;
                            break :blk true;
                        }
                        try m.write(i.a + 1, position);
                        break :blk true;
                    },
                    .counter_next => blk: {
                        const n = m.registers[i.a];
                        if (i.b == none) {
                            pc += 1;
                            break :blk position != m.registers[i.a + 1];
                        }
                        if (position == m.registers[i.a + 1] and n >= instructions[i.b + 1].a) break :blk false;
                        try m.write(i.a, n +| 1);
                        pc = i.b;
                        break :blk true;
                    },
                    .run => blk: {
                        const unit = instructions[pc + 1];
                        var n: u32 = 0;
                        var lowest = position;
                        while (n < i.b) {
                            const after = m.step(unit, position) orelse break;
                            position = after;
                            n += 1;
                            if (n == i.a) lowest = position;
                        }
                        if (n < i.a) break :blk false;
                        if (position != lowest) try m.stack.append(m.gpa, .{ .pc = pc | run_flag, .position = position, .extra = lowest });
                        pc += 2;
                        break :blk true;
                    },
                    .run_lazy => blk: {
                        const unit = instructions[pc + 1];
                        for (0..i.a) |_| position = m.step(unit, position) orelse break :blk false;
                        if (i.b > i.a) try m.stack.append(m.gpa, .{ .pc = pc | run_flag, .position = position, .extra = i.b - i.a });
                        pc += 2;
                        break :blk true;
                    },
                    .set_not, .fail => false,
                };
                if (ok) continue;
                if (@atomicLoad(bool, m.stopped, .monotonic)) return error.Terminated;
                while (true) {
                    if (m.stack.items.len == base) return null;
                    const e = &m.stack.items[m.stack.items.len - 1];
                    if (e.pc == restore_flag) {
                        m.registers[e.extra] = e.position;
                        m.stack.items.len -= 1;
                        continue;
                    }
                    if (e.pc & run_flag != 0) {
                        const at_run = e.pc & ~run_flag;
                        const op = instructions[at_run];
                        if (op.op == .run) {
                            if (op.backward) {
                                e.position += 1;
                                if (m.full and e.position < m.text.len and isLow(m.text[e.position]) and isHigh(m.text[e.position - 1])) e.position += 1;
                            } else {
                                e.position -= 1;
                                if (m.full and e.position > 0 and isLow(m.text[e.position]) and isHigh(m.text[e.position - 1])) e.position -= 1;
                            }
                            position = e.position;
                            if (e.position == e.extra) m.stack.items.len -= 1;
                        } else {
                            const after = m.step(instructions[at_run + 1], e.position) orelse {
                                m.stack.items.len -= 1;
                                continue;
                            };
                            e.position = after;
                            position = after;
                            if (e.extra != none) e.extra -= 1;
                            if (e.extra == 0) m.stack.items.len -= 1;
                        }
                        pc = at_run + 2;
                        break;
                    }
                    pc = e.pc;
                    position = e.position;
                    const lazy = e.extra;
                    m.stack.items.len -= 1;
                    if (lazy > 1) try m.write(lazy - 1, position);
                    break;
                }
            }
        }

        fn unwind(m: *M, mark: usize) void {
            while (m.stack.items.len > mark) {
                const e = m.stack.pop().?;
                if (e.pc == restore_flag) m.registers[e.extra] = e.position;
            }
        }
    };
}

fn expectMatch(pattern: []const u8, flags: []const u8, text: []const u8, expected: ?[]const []const u8) !void {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{};
    const p = try compile(arena.allocator(), arena.allocator(), .{ .narrow = pattern }, Flags.parse(.{ .narrow = flags }).?, &diagnostics);
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    const r = try p.exec(gpa, &scratch, .{ .narrow = text }, 0, false);
    errdefer std.debug.print("/{s}/{s} on {s}\n", .{ pattern, flags, text });
    if (expected) |e| {
        const c = r orelse return error.NoMatch;
        for (e, 0..) |x, i| {
            const got = if (c[i * 2] == none) "?" else text[c[i * 2]..c[i * 2 + 1]];
            try std.testing.expectEqualStrings(x, got);
        }
    } else try std.testing.expect(r == null);
}

test "matching" {
    try expectMatch("a(b*)c", "", "xxabbbc", &.{ "abbbc", "bbb" });
    try expectMatch("(a|ab)(c|bcd)(d*)", "", "abcd", &.{ "abcd", "a", "bcd", "" });
    try expectMatch("(z)((a+)?(b+)?(c))*", "", "zaacbbbcac", &.{ "zaacbbbcac", "z", "ac", "a", "?", "c" });
    try expectMatch("(?=(a+))a*b\\1", "", "baaabac", &.{ "aba", "a" });
    try expectMatch("(.*?)a(?!(a+)b\\2c)\\2(.*)", "", "baaabaac", &.{ "baaabaac", "ba", "?", "abaac" });
    try expectMatch("(?<=\\$)\\d+(\\.\\d*)?", "", "$10.53", &.{ "10.53", ".53" });
    try expectMatch("(?<=(\\d+)(\\d+))$", "", "1053", &.{ "", "1", "053" });
    try expectMatch("(?<!a)b", "", "abb", &.{"b"});
    try expectMatch("(a*)*", "", "b", &.{ "", "?" });
    try expectMatch("(?:a|b){2,3}?c", "", "ababc", &.{"babc"});
    try expectMatch("[^a-c]+?d", "", "abxyd", &.{"xyd"});
    try expectMatch("HeLLo\\b", "i", "say hello", &.{"hello"});
    try expectMatch("^b$", "m", "a\nb\nc", &.{"b"});
    try expectMatch("(?<y>\\d{4})-(?<m>\\d\\d)", "", "on 2024-05", &.{ "2024-05", "2024", "05" });
    try expectMatch("\\p{Lu}\\p{Ll}+", "u", "the Cat", &.{"Cat"});
    try expectMatch("[\\w--[aeiou]]+", "v", "aebcd", &.{"bcd"});
    try expectMatch("x{0}y", "", "xy", &.{"y"});
    try expectMatch("(?:x{2})+$", "", "xxxxx", &.{"xxxx"});
    try expectMatch("a.c", "", "a\nc", null);
    try expectMatch("a.c", "s", "a\nc", &.{"a\nc"});
    try expectMatch("(?i:A)b", "", "ab", &.{"ab"});
}
