const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;

pub const String = struct {
    len: u32,
    hash: u32 = 0,
    wide: bool,
    storage: enum(u8) { inline_, owned, static, rope },
    atom: bool = false,
    data: union { narrow: [*]const u8, wide: [*]const u16, rope: struct { left: *String, right: *String } },

    pub const Slice = union(enum) {
        narrow: []const u8,
        wide: []const u16,

        pub fn at(s: Slice, i: usize) u16 {
            return switch (s) {
                .narrow => |n| n[i],
                .wide => |w| w[i],
            };
        }

        pub fn len(s: Slice) usize {
            return switch (s) {
                inline else => |x| x.len,
            };
        }

        pub fn sub(s: Slice, start: usize, end: usize) Slice {
            return switch (s) {
                .narrow => |n| .{ .narrow = n[start..end] },
                .wide => |w| .{ .wide = w[start..end] },
            };
        }

        pub fn codePointAt(s: Slice, i: usize) struct { u21, u2 } {
            const c = s.at(i);
            if (c >= 0xD800 and c < 0xDC00 and i + 1 < s.len()) {
                const d = s.at(i + 1);
                if (d >= 0xDC00 and d < 0xE000) return .{ 0x10000 + ((@as(u21, c) - 0xD800) << 10) + (d - 0xDC00), 2 };
            }
            return .{ c, 1 };
        }

        pub fn find(s: Slice, needle: Slice, start: usize) ?usize {
            const n = needle.len();
            if (n == 0) return if (start <= s.len()) start else null;
            if (s.len() < n) return null;
            if (s == .narrow and needle == .narrow) return std.mem.findPos(u8, s.narrow, start, needle.narrow);
            if (s == .wide and needle == .wide) return std.mem.findPos(u16, s.wide, start, needle.wide);
            var i = start;
            outer: while (i + n <= s.len()) : (i += 1) {
                for (0..n) |k| if (s.at(i + k) != needle.at(k)) continue :outer;
                return i;
            }
            return null;
        }

        pub fn findLast(s: Slice, needle: Slice, start: usize) ?usize {
            const n = needle.len();
            if (s.len() < n) return null;
            var i = @min(start, s.len() - n) + 1;
            outer: while (i > 0) {
                i -= 1;
                for (0..n) |k| if (s.at(i + k) != needle.at(k)) continue :outer;
                return i;
            }
            return null;
        }

        pub fn eql(a: Slice, b: Slice) bool {
            if (a.len() != b.len()) return false;
            if (a == .narrow and b == .narrow) return std.mem.eql(u8, a.narrow, b.narrow);
            if (a == .wide and b == .wide) return std.mem.eql(u16, a.wide, b.wide);
            for (0..a.len()) |i| if (a.at(i) != b.at(i)) return false;
            return true;
        }

        pub fn order(a: Slice, b: Slice) std.math.Order {
            const n = @min(a.len(), b.len());
            for (0..n) |i| if (a.at(i) != b.at(i)) return std.math.order(a.at(i), b.at(i));
            return std.math.order(a.len(), b.len());
        }

        pub fn hash(s: Slice) u32 {
            var h: u32 = 0x811C9DC5;
            switch (s) {
                inline else => |x| for (x) |c| {
                    h = (h ^ c) *% 0x01000193;
                },
            }
            return if (h == 0) 1 else h;
        }
    };

    const max_inline = Heap.max_cell - @sizeOf(String);

    pub fn trace(s: *String, h: *Heap) void {
        switch (s.storage) {
            .rope => {
                h.markCell(s.data.rope.left);
                h.markCell(s.data.rope.right);
            },
            .owned => h.countExternal(s.byteLength()),
            else => {},
        }
    }

    pub const lazy_finalize = true;

    pub fn finalize(s: *String, gpa: Allocator) void {
        if (s.storage != .owned) return;
        if (s.wide) gpa.free(s.data.wide[0..s.len]) else gpa.free(s.data.narrow[0..s.len]);
    }

    fn byteLength(s: *const String) usize {
        return @as(usize, s.len) << @intFromBool(s.wide);
    }

    fn allocate(h: *Heap, T: type, len: usize) Allocator.Error!struct { *String, []T } {
        const bytes = len * @sizeOf(T);
        const wide = T == u16;
        if (len > max_length) return error.OutOfMemory;
        if (bytes <= max_inline) {
            const s = try h.createWithTail(String, bytes);
            const tail: [*]T = @ptrFromInt(@intFromPtr(s) + @sizeOf(String));
            s.* = .{ .len = @intCast(len), .wide = wide, .storage = .inline_, .data = if (wide) .{ .wide = tail } else .{ .narrow = tail } };
            return .{ s, tail[0..len] };
        }
        const memory = try h.gpa.alloc(T, len);
        errdefer h.gpa.free(memory);
        h.external(bytes);
        const s = try h.create(String);
        s.* = .{ .len = @intCast(len), .wide = wide, .storage = .owned, .data = if (wide) .{ .wide = memory.ptr } else .{ .narrow = memory.ptr } };
        h.registerFinalizer(s);
        return .{ s, memory };
    }

    pub const max_length = (1 << 29) - 24;

    pub fn fromLatin1(h: *Heap, text: []const u8) Allocator.Error!*String {
        const s, const out = try allocate(h, u8, text.len);
        @memcpy(out, text);
        return s;
    }

    pub fn fromUtf16(h: *Heap, text: []const u16) Allocator.Error!*String {
        for (text) |c| {
            if (c > 0xFF) {
                const s, const out = try allocate(h, u16, text.len);
                @memcpy(out, text);
                return s;
            }
        }
        const s, const out = try allocate(h, u8, text.len);
        for (text, out) |c, *o| o.* = @intCast(c);
        return s;
    }

    pub fn fromSlice(h: *Heap, text: Slice) Allocator.Error!*String {
        switch (text) {
            .narrow => |n| return try fromLatin1(h, n),
            .wide => |w| return try fromUtf16(h, w),
        }
    }

    pub fn fromUtf8(h: *Heap, text: []const u8) Allocator.Error!*String {
        var ascii = true;
        for (text) |c| if (c >= 0x80) {
            ascii = false;
            break;
        };
        if (ascii) return try fromLatin1(h, text);
        var len: usize = 0;
        var max: u21 = 0;
        var it: Decoder = .{ .bytes = text };
        while (it.next()) |c| {
            len += if (c >= 0x10000) 2 else 1;
            max = @max(max, c);
        }
        it.i = 0;
        if (max <= 0xFF) {
            const s, const out = try allocate(h, u8, len);
            for (out) |*o| o.* = @intCast(it.next().?);
            return s;
        }
        const s, const out = try allocate(h, u16, len);
        var i: usize = 0;
        while (it.next()) |c| {
            if (c >= 0x10000) {
                out[i] = @intCast(0xD800 + ((c - 0x10000) >> 10));
                out[i + 1] = @intCast(0xDC00 + ((c - 0x10000) & 0x3FF));
                i += 2;
            } else {
                out[i] = @intCast(c);
                i += 1;
            }
        }
        return s;
    }

    pub fn concat(h: *Heap, a: *String, b: *String) Allocator.Error!*String {
        if (a.len == 0) return b;
        if (b.len == 0) return a;
        const len = @as(usize, a.len) + b.len;
        if (len > max_length) return error.OutOfMemory;
        if (len < 32) {
            const x = try a.slice(h);
            const y = try b.slice(h);
            if (x == .narrow and y == .narrow) {
                const s, const out = try allocate(h, u8, len);
                @memcpy(out[0..a.len], x.narrow);
                @memcpy(out[a.len..], y.narrow);
                return s;
            }
            const s, const out = try allocate(h, u16, len);
            for (0..a.len) |i| out[i] = x.at(i);
            for (0..b.len) |i| out[a.len + i] = y.at(i);
            return s;
        }
        const s = try h.create(String);
        s.* = .{ .len = @intCast(len), .wide = a.wide or b.wide, .storage = .rope, .data = .{ .rope = .{ .left = a, .right = b } } };
        return s;
    }

    pub fn slice(s: *String, h: *Heap) Allocator.Error!Slice {
        if (s.storage == .rope) try s.flatten(h);
        return s.flat();
    }

    pub fn flat(s: *const String) Slice {
        std.debug.assert(s.storage != .rope);
        return if (s.wide) .{ .wide = s.data.wide[0..s.len] } else .{ .narrow = s.data.narrow[0..s.len] };
    }

    fn flatten(s: *String, h: *Heap) Allocator.Error!void {
        @branchHint(.unlikely);
        if (s.wide) {
            const out = try h.gpa.alloc(u16, s.len);
            errdefer h.gpa.free(out);
            try s.writeRope(h.gpa, u16, out);
            s.data = .{ .wide = out.ptr };
        } else {
            const out = try h.gpa.alloc(u8, s.len);
            errdefer h.gpa.free(out);
            try s.writeRope(h.gpa, u8, out);
            s.data = .{ .narrow = out.ptr };
        }
        s.storage = .owned;
        h.registerFinalizer(s);
        h.external(s.byteLength());
    }

    fn writeRope(s: *const String, gpa: Allocator, T: type, out: []T) Allocator.Error!void {
        var stack: std.ArrayList(*const String) = .empty;
        defer stack.deinit(gpa);
        var end = out.len;
        var current: *const String = s;
        while (true) {
            if (current.storage == .rope) {
                try stack.append(gpa, current.data.rope.left);
                current = current.data.rope.right;
                continue;
            }
            const start = end - current.len;
            switch (current.flat()) {
                .narrow => |n| if (T == u8) @memcpy(out[start..end], n) else for (n, out[start..end]) |c, *o| {
                    o.* = c;
                },
                .wide => |w| if (T == u16) @memcpy(out[start..end], w) else unreachable,
            }
            end = start;
            current = stack.pop() orelse return;
        }
    }

    pub fn eql(a: *const String, b: *const String) bool {
        if (a == b) return true;
        if (a.len != b.len or (a.atom and b.atom)) return false;
        if (a.hash != 0 and b.hash != 0 and a.hash != b.hash) return false;
        if (a.storage != .rope and b.storage != .rope) return a.flat().eql(b.flat());
        var x: Leaves = .init(a);
        var y: Leaves = .init(b);
        var xs = x.nextSlice() orelse return true;
        var ys = y.nextSlice() orelse return true;
        while (true) {
            const n = @min(xs.len(), ys.len());
            if (!xs.sub(0, n).eql(ys.sub(0, n))) return false;
            xs = xs.sub(n, xs.len());
            ys = ys.sub(n, ys.len());
            if (xs.len() == 0) xs = x.nextSlice() orelse return true;
            if (ys.len() == 0) ys = y.nextSlice() orelse return true;
        }
    }

    pub fn toUtf8(s: *String, h: *Heap, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try appendUtf8(gpa, &out, try s.slice(h));
        return out.toOwnedSlice(gpa);
    }
};

const Leaves = struct {
    stack: [64]*const String = undefined,
    depth: usize = 0,
    root: *const String,
    pos: usize = 0,
    overflowed: bool = false,

    fn init(s: *const String) Leaves {
        var l: Leaves = .{ .root = s };
        l.push(s);
        return l;
    }

    fn push(l: *Leaves, s: *const String) void {
        if (l.depth < l.stack.len) {
            l.stack[l.depth] = s;
            l.depth += 1;
        } else {
            l.overflowed = true;
        }
    }

    fn nextSlice(l: *Leaves) ?String.Slice {
        if (l.overflowed) return l.nextSliceFallback();
        while (l.depth > 0) {
            l.depth -= 1;
            var s = l.stack[l.depth];
            while (s.storage == .rope) {
                if (l.depth >= l.stack.len) {
                    l.overflowed = true;
                    return l.nextSliceFallback();
                }
                l.stack[l.depth] = s.data.rope.right;
                l.depth += 1;
                s = s.data.rope.left;
            }
            if (s.len > 0) {
                l.pos += s.len;
                return s.flat();
            }
        }
        return null;
    }

    fn nextSliceFallback(l: *Leaves) ?String.Slice {
        if (l.pos >= l.root.len) return null;
        var s = l.root;
        var i = l.pos;
        while (s.storage == .rope) {
            const left = s.data.rope.left;
            if (i < left.len) s = left else {
                i -= left.len;
                s = s.data.rope.right;
            }
        }
        const sl = s.flat();
        const part = sl.sub(i, sl.len());
        l.pos += part.len();
        return part;
    }
};

fn asciiLength(text: []const u8) usize {
    const Block = @Vector(32, u8);
    var i: usize = 0;
    while (i + 32 <= text.len) : (i += 32) {
        const block: Block = text[i..][0..32].*;
        if (@reduce(.Or, block) >= 0x80) break;
    }
    while (i < text.len and text[i] < 0x80) i += 1;
    return i;
}

pub fn appendUtf8(gpa: Allocator, out: *std.ArrayList(u8), text: String.Slice) Allocator.Error!void {
    switch (text) {
        .narrow => |n| {
            try out.ensureUnusedCapacity(gpa, n.len);
            const plain = asciiLength(n);
            out.appendSliceAssumeCapacity(n[0..plain]);
            for (n[plain..]) |c| if (c < 0x80) try out.append(gpa, c) else try out.appendSlice(gpa, &.{ 0xC0 | c >> 6, 0x80 | (c & 0x3F) });
        },
        .wide => |w| {
            var i: usize = 0;
            while (i < w.len) {
                const code, const n = text.codePointAt(i);
                i += n;
                var buffer: [4]u8 = undefined;
                const len = std.unicode.wtf8Encode(code, &buffer) catch unreachable;
                try out.appendSlice(gpa, buffer[0..len]);
            }
        },
    }
}

pub const Decoder = struct {
    bytes: []const u8,
    i: usize = 0,

    pub fn next(d: *Decoder) ?u21 {
        if (d.i >= d.bytes.len) return null;
        const c = d.bytes[d.i];
        if (c < 0x80) {
            d.i += 1;
            return c;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        if (len > 1 and d.i + len <= d.bytes.len) if (std.unicode.wtf8Decode(d.bytes[d.i..][0..len])) |code| {
            d.i += len;
            return code;
        } else |_| {};
        d.i += 1;
        while (d.i < d.bytes.len and d.bytes[d.i] & 0xC0 == 0x80) d.i += 1;
        return 0xFFFD;
    }
};

pub const Symbol = struct {
    description: ?*String,
    private: bool = false,
    registered: bool = false,

    pub fn trace(s: *Symbol, h: *Heap) void {
        h.markOptional(s.description);
    }
};

pub const Atoms = struct {
    table: std.HashMapUnmanaged(*String, void, Context, 60) = .empty,

    const Context = struct {
        pub fn hash(_: Context, s: *String) u64 {
            return spread(s.hash);
        }
        pub fn eql(_: Context, a: *String, b: *String) bool {
            return a == b;
        }
    };

    const Lookup = struct {
        hash_value: u32,
        pub fn hash(c: Lookup, _: String.Slice) u64 {
            return spread(c.hash_value);
        }
        pub fn eql(c: Lookup, a: String.Slice, b: *String) bool {
            return b.hash == c.hash_value and a.eql(b.flat());
        }
    };

    fn spread(h: u32) u64 {
        return @as(u64, h) *% 0x9E37_79B9_7F4A_7C15;
    }

    pub fn deinit(a: *Atoms, gpa: Allocator) void {
        a.table.deinit(gpa);
    }

    pub fn intern(a: *Atoms, h: *Heap, s: *String) Allocator.Error!*String {
        if (s.atom) return s;
        const text = try s.slice(h);
        if (s.hash == 0) s.hash = text.hash();
        const entry = try a.table.getOrPutContextAdapted(h.gpa, text, Lookup{ .hash_value = s.hash }, .{});
        if (entry.found_existing) return entry.key_ptr.*;
        s.atom = true;
        entry.key_ptr.* = s;
        return s;
    }

    pub fn internSlice(a: *Atoms, h: *Heap, text: String.Slice) Allocator.Error!*String {
        const hash = text.hash();
        if (a.table.getKeyAdapted(text, Lookup{ .hash_value = hash })) |s| return s;
        const s = try String.fromSlice(h, text);
        s.hash = hash;
        return a.intern(h, s);
    }

    pub fn dropDead(a: *Atoms) void {
        var it = a.table.keyIterator();
        while (it.next()) |key| if (!Heap.isMarked(key.*)) a.table.removeByPtr(key);
    }
};

pub fn arrayIndex(text: String.Slice) ?u31 {
    const n = text.len();
    if (n == 0 or n > 10) return null;
    if (text.at(0) == '0') return if (n == 1) 0 else null;
    var value: u64 = 0;
    for (0..n) |i| {
        const c = text.at(i);
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
    }
    return if (value < std.math.maxInt(i32)) @intCast(value) else null;
}
