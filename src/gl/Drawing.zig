const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const lane = @import("lane.zig");
const Machine = @import("Machine.zig");
const Program = @import("Program.zig");
const Texture = @import("Texture.zig");
const V = lane.V;
const lanes = lane.count;
const Mask = Machine.Mask;
const both = Machine.both;
const Edges = @Vector(lanes, i64);
const Color = @Vector(4, f32);

const Drawing = @This();

pub const Stencil = extern struct { func: f64, ref: f64, read: f64, write: f64, fail: f64, depth_fail: f64, pass: f64 };
pub const Attribute = extern struct { enabled: f64, size: f64, type: f64, normalized: f64, stride: f64, offset: f64, value: [4]f64, divisor: f64, whole: f64 };

pub const State = extern struct {
    mode: f64,
    first: f64,
    count: f64,
    index_size: f64,
    index_offset: f64,
    size: [2]f64,
    viewport: [4]f64,
    depth_range: [2]f64,
    scissors: f64,
    scissor: [4]f64,
    cull: f64,
    clockwise: f64,
    depth_test: f64,
    depth_func: f64,
    depth_mask: f64,
    blend: f64,
    equations: [2]f64,
    factors: [4]f64,
    blend_color: [4]f64,
    color_mask: [4]f64,
    stencil_test: f64,
    stencils: [2]Stencil,
    offsets: f64,
    offset_factor: f64,
    offset_units: f64,
    line_width: f64,
    instances: f64,
    ignores_fragments: f64,
    restarts: f64,
    unused: [4]f64,
    attributes: [16]Attribute,
};

pub const Target = struct { data: []u8, format: Texture.Format, channels: u4 };

const Point = struct { x: f64, y: f64, z: f32, w: f32, values: []f32 };
const Rect = struct { left: i32, bottom: i32, right: i32, top: i32 };
const Piece = struct { points: [3]Point, corners: [3][2]i64, area: i64, bounds: Rect, front: bool, shift: f32, sprite: ?[3]f32, provoking: []const f32 };

const tile = 8;
const Grid = struct {
    left: usize = std.math.maxInt(usize),
    bottom: usize = std.math.maxInt(usize),
    right: usize = 0,
    top: usize = 0,

    fn of(r: Rect) Grid {
        return .{ .left = @intCast(@divFloor(r.left, tile)), .bottom = @intCast(@divFloor(r.bottom, tile)), .right = @intCast(@divFloor(r.right - 1, tile) + 1), .top = @intCast(@divFloor(r.top - 1, tile) + 1) };
    }

    fn with(g: Grid, o: Grid) Grid {
        return .{ .left = @min(g.left, o.left), .bottom = @min(g.bottom, o.bottom), .right = @max(g.right, o.right), .top = @max(g.top, o.top) };
    }

    fn row(g: Grid, o: Grid, y: usize) [2]usize {
        const start = (y - g.bottom) * (g.right - g.left);
        return .{ start + o.left - g.left, start + o.right - g.left };
    }
};

const max_pieces = 1 << 14;
const max_workers = 32;
const least_work = 50_000;
const vertices_each = 256;

io: Io,
arena: Allocator,
temporary: std.heap.ArenaAllocator,
program: *Program,
state: State,
buffers: [16][]const u8,
indices: []const u8,
targets: [4]?Target,
blocks: []const []const u8 = &.{},
captured: std.ArrayList(f32) = .empty,
passed: u32 = 0,
primitives: u32 = 0,
provoking: []const f32 = &.{},
depth: []align(4) u8,
stencil: []u8,
textures: []const ?Texture,
width: i32 = 0,
height: i32 = 0,
bounds: Rect = undefined,
inside: Rect = undefined,
stride: usize = 0,
shaded: []f32 = &.{},
pieces: std.ArrayList(Piece) = .empty,
pixels: u64 = 0,
grid: Grid = .{},
has_flat: bool = false,
sprite: ?[3]f32 = null,

fn int(x: f64) i32 {
    return @intFromFloat(std.math.clamp(x, -1073741824, 1073741823));
}

fn isOn(x: f64) bool {
    return x != 0;
}

fn component(kind: u32, bytes: []const u8, normalized: bool) f32 {
    switch (kind) {
        inline 0x1400, 0x1401, 0x1402, 0x1403 => |k| {
            const T = switch (k) {
                0x1400 => i8,
                0x1401 => u8,
                0x1402 => i16,
                else => u16,
            };
            const x: f32 = @floatFromInt(std.mem.readInt(T, bytes[0..@sizeOf(T)], .little));
            return if (normalized) @max(-1, x / @as(f32, @floatFromInt(std.math.maxInt(T)))) else x;
        },
        inline 0x1404, 0x1405 => |k| {
            const T = if (k == 0x1404) i32 else u32;
            const x: f64 = @floatFromInt(std.mem.readInt(T, bytes[0..4], .little));
            return @floatCast(if (normalized) @max(-1, x / @as(f64, std.math.maxInt(T))) else x);
        },
        0x140B => return @as(f16, @bitCast(std.mem.readInt(u16, bytes[0..2], .little))),
        else => return @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
    }
}

/// The bits of a whole number, signed or not.
pub fn wholeBits(x: f64) u32 {
    return @truncate(@as(u64, @bitCast(@as(i64, @intFromFloat(std.math.clamp(x, -2147483648, 4294967295))))));
}

pub fn wholeComponent(kind: u32, bytes: []const u8) f32 {
    const x: i32 = switch (kind) {
        0x1400 => @as(i8, @bitCast(bytes[0])),
        0x1401 => bytes[0],
        0x1402 => std.mem.readInt(i16, bytes[0..2], .little),
        0x1403 => std.mem.readInt(u16, bytes[0..2], .little),
        else => std.mem.readInt(i32, bytes[0..4], .little),
    };
    return @bitCast(x);
}

fn packedComponents(word: u32, is_signed: bool, normalized: bool) [4]f32 {
    var out: [4]f32 = undefined;
    for (&out, [_]u5{ 0, 10, 20, 30 }) |*o, shift| {
        const bits: u5 = if (shift == 30) 2 else 10;
        const raw = word << (31 - (shift + bits - 1));
        const x: f32 = if (is_signed) @floatFromInt(@as(i32, @bitCast(raw)) >> (31 - bits + 1)) else @floatFromInt(raw >> (31 - bits + 1));
        const most: f32 = @floatFromInt((@as(u32, 1) << (if (is_signed) bits - 1 else bits)) - 1);
        o.* = if (normalized) @max(-1, x / most) else x;
    }
    return out;
}

fn fetch(d: *const Drawing, slot: usize, index: u64) [4]f32 {
    const a = d.state.attributes[slot];
    const is_whole = isOn(a.whole);
    var out: [4]f32 = .{ 0, 0, 0, if (is_whole) @bitCast(@as(i32, 1)) else 1 };
    if (!isOn(a.enabled)) {
        for (&out, a.value) |*o, v| o.* = if (is_whole) @bitCast(wholeBits(v)) else @floatCast(v);
        return out;
    }
    const kind: u32 = @intCast(int(a.type));
    const width: u64 = switch (kind) {
        0x1400, 0x1401 => 1,
        0x1402, 0x1403, 0x140B => 2,
        else => 4,
    };
    const is_packed = kind == 0x8368 or kind == 0x8D9F;
    const size: u64 = if (is_packed) 1 else @intCast(int(a.size));
    const stride: u64 = if (a.stride == 0) size * width else @intCast(int(a.stride));
    const from = @as(u64, @intCast(int(a.offset))) + index * stride;
    const bytes = d.buffers[slot];
    if (from + size * width > bytes.len) return out;
    if (is_packed) return packedComponents(std.mem.readInt(u32, bytes[@intCast(from)..][0..4], .little), kind == 0x8D9F, isOn(a.normalized));
    for (0..@intCast(size)) |i| out[i] = if (is_whole) wholeComponent(kind, bytes[@intCast(from + i * width)..]) else component(kind, bytes[@intCast(from + i * width)..], isOn(a.normalized));
    return out;
}

fn indexAt(d: *const Drawing, i: u64) ?u32 {
    const size: u64 = @intCast(int(d.state.index_size));
    if (size == 0) return @intCast(@as(u64, @intCast(int(d.state.first))) + i);
    const start: u64 = @as(u64, @intCast(int(d.state.index_offset))) + i * size;
    if (start + size > d.indices.len) return null;
    const bytes = d.indices[@intCast(start)..];
    return switch (size) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes[0..2], .little),
        else => std.mem.readInt(u32, bytes[0..4], .little),
    };
}

pub fn run(d: *Drawing, values: []const f32) Allocator.Error!void {
    const p = d.program;
    const s = &d.state;
    d.width = int(s.size[0]);
    d.height = int(s.size[1]);
    d.bounds = .{ .left = 0, .bottom = 0, .right = d.width, .top = d.height };
    if (isOn(s.scissors)) d.bounds = intersect(d.bounds, s.scissor);
    d.inside = intersect(d.bounds, s.viewport);
    for (p.uniforms.items) |u| for (0..u.type.size()) |i| {
        const v: V = @splat(if (u.at + i < values.len) values[u.at + i] else 0);
        for (u.regs, p.regs) |r, regs| if (r) |x| {
            regs[x + i] = v;
        };
    };
    for (p.members.items) |m| {
        const bytes = if (m.block < d.blocks.len) d.blocks[m.block] else "";
        const each = @as(usize, m.type.cols) * m.type.rows;
        for (0..m.type.size()) |i| {
            const col = i % each / m.type.rows;
            const row = i % m.type.rows;
            const place = if (m.type.cols == 1) row * 4 else if (m.by_rows) row * 16 + col * 4 else col * 16 + row * 4;
            const from = m.offset + i / each * m.array_stride + place;
            const word: u32 = if (from + 4 <= bytes.len) std.mem.readInt(u32, bytes[from..][0..4], .little) else 0;
            const v: V = @splat(if (m.type.base == .bool) (if (word != 0) 1 else 0) else @bitCast(word));
            for (m.regs, p.regs) |r, regs| if (r) |x| {
                regs[x + i] = v;
            };
        }
    }
    for (p.varyings.items) |v| d.has_flat = d.has_flat or v.is_flat;
    const count: usize = @intCast(int(s.count));
    const list = try d.arena.alloc(u32, count);
    var highest: u32 = 0;
    for (list, 0..) |*x, i| {
        x.* = d.indexAt(i) orelse return;
        if (isOn(s.restarts) and d.state.index_size > 0 and x.* == @as(u32, restart) >> @intCast(32 - 8 * @max(1, @as(u6, @intCast(int(s.index_size)))))) {
            x.* = restart;
            continue;
        }
        highest = @max(highest, x.*);
    }
    if (count == 0 or highest > 1 << 24) return;
    const slots = try d.arena.alloc(u32, highest + 1);
    @memset(slots, std.math.maxInt(u32));
    var unique: std.ArrayList(u32) = .empty;
    for (list) |*x| {
        if (x.* == restart) continue;
        if (slots[x.*] == std.math.maxInt(u32)) {
            slots[x.*] = @intCast(unique.items.len);
            try unique.append(d.arena, x.*);
        }
        x.* = slots[x.*];
    }
    d.stride = 5 + p.varyings.items.len + p.captures.items.len;
    d.shaded = try d.arena.alloc(f32, unique.items.len * d.stride);
    for (0..@intCast(int(s.instances))) |instance| {
        try d.shadeAll(unique.items, instance);
        var from: usize = 0;
        while (from < list.len) {
            const end = std.mem.findScalarPos(u32, list, from, restart) orelse list.len;
            try d.assemble(list[from..end]);
            from = end + 1;
        }
    }
    try d.flush();
}

const Worker = struct {
    d: *const Drawing,
    stage: usize,
    regs: []V,
    next: *std.atomic.Value(u32),
    end: u32,
    job: union(enum) {
        vertices: struct { list: []const u32, instance: usize },
        tiles: struct { starts: []const u32, order: []const u32 },
    },
    passed: u32 = 0,

    fn start(w: *Worker) void {
        const p = w.d.program;
        if (w.regs.ptr != p.regs[w.stage].ptr) @memcpy(w.regs, p.regs[w.stage]);
        var machine: Machine = .{ .regs = w.regs, .textures = w.d.textures, .lookups = p.stages[w.stage].lookups.items };
        while (true) {
            const i = w.next.fetchAdd(1, .monotonic);
            if (i >= w.end) return;
            switch (w.job) {
                .vertices => |v| {
                    const from = @as(usize, i) * vertices_each;
                    w.d.shade(&machine, v.list[from..@min(v.list.len, from + vertices_each)], from, v.instance);
                },
                .tiles => |b| {
                    const g = w.d.grid;
                    const columns = g.right - g.left;
                    const corner: [2]i32 = .{ @intCast((g.left + i % columns) * tile), @intCast((g.bottom + i / columns) * tile) };
                    for (b.order[b.starts[i]..b.starts[i + 1]]) |k| fill(w, &machine, &w.d.pieces.items[k], corner);
                },
            }
        }
    }
};

fn work(d: *Drawing, stage: usize, wanted: u64, end: u32, job: @FieldType(Worker, "job")) Allocator.Error!void {
    const p = d.program;
    const cores = std.Thread.getCpuCount() catch 1;
    const count: usize = @intCast(@max(1, @min(wanted, end, cores, max_workers)));
    const len = p.regs[stage].len;
    const copies = if (count > 1) try p.copiesOf(stage, @min(cores, max_workers)) else p.regs[stage];
    var next: std.atomic.Value(u32) = .init(0);
    var workers: [max_workers]Worker = undefined;
    for (workers[0..count], 0..) |*w, i| w.* = .{ .d = d, .stage = stage, .regs = copies[i * len ..][0..len], .next = &next, .end = end, .job = job };
    var group: Io.Group = .init;
    for (workers[1..count]) |*w| group.async(d.io, Worker.start, .{w});
    workers[0].start();
    group.await(d.io) catch |err| switch (err) {
        error.Canceled => d.io.recancel(),
    };
    for (workers[0..count]) |w| d.passed += w.passed;
}

fn shadeAll(d: *Drawing, vertices: []const u32, instance: usize) Allocator.Error!void {
    const parts = std.math.divCeil(usize, vertices.len, vertices_each) catch unreachable;
    try d.work(0, parts, @intCast(parts), .{ .vertices = .{ .list = vertices, .instance = instance } });
}

fn flush(d: *Drawing) Allocator.Error!void {
    if (d.pieces.items.len > 0) {
        const a = d.temporary.allocator();
        const g = d.grid;
        const tiles = (g.right - g.left) * (g.top - g.bottom);
        const starts = try a.alloc(u32, tiles + 2);
        @memset(starts, 0);
        for (d.pieces.items) |p| {
            const o: Grid = .of(p.bounds);
            for (o.bottom..o.top) |y| {
                const from, const to = g.row(o, y);
                for (starts[2..][from..to]) |*n| n.* += 1;
            }
        }
        for (starts[1..], starts[0 .. tiles + 1]) |*x, before| x.* += before;
        const order = try a.alloc(u32, starts[tiles + 1]);
        for (d.pieces.items, 0..) |p, k| {
            const o: Grid = .of(p.bounds);
            for (o.bottom..o.top) |y| {
                const from, const to = g.row(o, y);
                for (starts[1..][from..to]) |*n| {
                    order[n.*] = @intCast(k);
                    n.* += 1;
                }
            }
        }
        try d.work(1, d.pixels * d.program.stages[1].code.items.len / least_work, @intCast(tiles), .{ .tiles = .{ .starts = starts, .order = order } });
    }
    d.pieces.clearRetainingCapacity();
    d.pixels = 0;
    d.grid = .{};
    _ = d.temporary.reset(.retain_capacity);
}

fn intersect(r: Rect, box: [4]f64) Rect {
    const left = int(box[0]);
    const bottom = int(box[1]);
    return .{ .left = @max(r.left, left), .bottom = @max(r.bottom, bottom), .right = @min(r.right, left +| int(box[2])), .top = @min(r.top, bottom +| int(box[3])) };
}

fn shade(d: *const Drawing, machine: *Machine, vertices: []const u32, start: usize, instance: usize) void {
    const p = d.program;
    const regs = machine.regs;
    const stage = &p.stages[0];
    if (stage.modern) regs[stage.instance_id] = @splat(@bitCast(@as(u32, @intCast(instance))));
    var from: usize = 0;
    while (from < vertices.len) : (from += lanes) {
        const batch = vertices[from..@min(vertices.len, from + lanes)];
        if (stage.modern) {
            var ids: [lanes]u32 = @splat(0);
            @memcpy(ids[0..batch.len], batch);
            regs[stage.vertex_id] = @bitCast(ids);
        }
        var slot: usize = 0;
        for (p.attributes.items) |a| for (0..a.type.cols) |col| {
            const divisor = int(d.state.attributes[slot].divisor);
            var columns: [4][lanes]f32 = @splat(@splat(0));
            for (batch, 0..) |v, i| {
                const x = d.fetch(slot, if (divisor > 0) instance / @as(usize, @intCast(divisor)) else v);
                for (&columns, x) |*c, y| c[i] = y;
            }
            for (0..a.type.rows) |row| regs[a.reg + col * a.type.rows + row] = columns[row];
            slot += 1;
        };
        for (stage.globals.items) |g| if (g.storage == .varying) @memset(regs[g.reg..][0..g.type.size()], @splat(0));
        @memset(regs[stage.position..][0..4], @splat(0));
        machine.run(stage.code.items);
        for (0..d.stride) |k| {
            const varyings = p.varyings.items;
            const column: [lanes]f32 = regs[if (k < 4) stage.position + k else if (k == 4) stage.point_size else if (k - 5 < varyings.len) varyings[k - 5].from else p.captures.items[k - 5 - varyings.len]];
            for (0..batch.len) |i| d.shaded[(start + from + i) * d.stride + k] = column[i];
        }
    }
}

fn vertex(d: *const Drawing, i: u32) []f32 {
    return d.shaded[i * d.stride ..][0..d.stride];
}

fn assemble(d: *Drawing, list: []const u32) Allocator.Error!void {
    const n = list.len;
    switch (int(d.state.mode)) {
        0 => for (list) |x| try d.drawPoint(d.vertex(x)),
        1 => {
            var i: usize = 0;
            while (i + 1 < n) : (i += 2) try d.drawLine(list[i], list[i + 1]);
        },
        2, 3 => |mode| {
            if (n < 2) return;
            for (1..@max(1, n)) |i| try d.drawLine(list[i - 1], list[i]);
            if (mode == 2 and n > 1) try d.drawLine(list[n - 1], list[0]);
        },
        4 => {
            var i: usize = 0;
            while (i + 2 < n) : (i += 3) try d.drawTriangle(list[i], list[i + 1], list[i + 2]);
        },
        5 => for (2..@max(2, n)) |i| if (i % 2 == 0) try d.drawTriangle(list[i - 2], list[i - 1], list[i]) else try d.drawTriangle(list[i - 1], list[i - 2], list[i]),
        else => for (2..@max(2, n)) |i| try d.drawTriangle(list[0], list[i - 1], list[i]),
    }
}

const restart = std.math.maxInt(u32);

fn begin(d: *Drawing, vertices: []const []const f32) Allocator.Error!bool {
    if (d.pieces.items.len >= max_pieces) try d.flush();
    if (d.has_flat) d.provoking = try d.temporary.allocator().dupe(f32, vertices[vertices.len - 1][5..]);
    d.primitives += 1;
    const count = d.program.captures.items.len;
    if (count > 0) for (vertices) |v| try d.captured.appendSlice(d.arena, v[v.len - count ..]);
    return !isOn(d.state.ignores_fragments);
}

const planes = 7;
const guard = 16;

fn distance(plane: usize, v: []const f32) f32 {
    return switch (plane) {
        0 => v[3] - 1e-7,
        1 => v[3] + v[2],
        2 => v[3] - v[2],
        3 => guard * v[3] + v[0],
        4 => guard * v[3] - v[0],
        5 => guard * v[3] + v[1],
        else => guard * v[3] - v[1],
    };
}

fn between(d: *Drawing, a: []const f32, b: []const f32, t: f32) Allocator.Error![]f32 {
    const out = try d.temporary.allocator().alloc(f32, a.len);
    for (out, a, b) |*o, x, y| o.* = x + (y - x) * t;
    return out;
}

fn project(d: *Drawing, v: []const f32) Allocator.Error!Point {
    const s = &d.state;
    const w = 1 / v[3];
    const values = try d.temporary.allocator().alloc(f32, d.program.varyings.items.len);
    for (values, v[5..][0..values.len]) |*o, x| o.* = x * w;
    const near = s.depth_range[0];
    return .{
        .x = s.viewport[0] + (@as(f64, v[0] * w) + 1) * s.viewport[2] / 2,
        .y = s.viewport[1] + (@as(f64, v[1] * w) + 1) * s.viewport[3] / 2,
        .z = @floatCast(near + (@as(f64, v[2] * w) + 1) * (s.depth_range[1] - near) / 2),
        .w = w,
        .values = values,
    };
}

fn drawTriangle(d: *Drawing, a: u32, b: u32, c: u32) Allocator.Error!void {
    if (!try d.begin(&.{ d.vertex(a), d.vertex(b), d.vertex(c) })) return;
    var polygon: [3 + planes][]const f32 = undefined;
    polygon[0..3].* = .{ d.vertex(a), d.vertex(b), d.vertex(c) };
    for (polygon[0..3]) |v| for (v[0..4]) |x| if (!std.math.isFinite(x)) return;
    var n: usize = 3;
    for (0..planes) |plane| {
        var clipped: [3 + planes][]const f32 = undefined;
        var m: usize = 0;
        const all = for (polygon[0..n]) |v| {
            if (distance(plane, v) < 0) break false;
        } else true;
        if (all) continue;
        for (0..n) |i| {
            const p = polygon[i];
            const q = polygon[(i + 1) % n];
            const x = distance(plane, p);
            const y = distance(plane, q);
            if (x >= 0) {
                clipped[m] = p;
                m += 1;
            }
            if ((x >= 0) != (y >= 0) and m < clipped.len) {
                clipped[m] = if (x >= 0) try d.between(p, q, x / (x - y)) else try d.between(q, p, y / (y - x));
                m += 1;
            }
        }
        polygon = clipped;
        n = m;
        if (n < 3) return;
    }
    var points: [3 + planes]Point = undefined;
    for (points[0..n], polygon[0..n]) |*p, v| p.* = try d.project(v);
    var area: f64 = 0;
    for (0..n) |i| {
        const p = points[i];
        const q = points[(i + 1) % n];
        area += p.x * q.y - q.x * p.y;
    }
    if (area == 0) return;
    const front = (area > 0) != isOn(d.state.clockwise);
    switch (int(d.state.cull)) {
        1 => if (front) return,
        2 => if (!front) return,
        3 => return,
        else => {},
    }
    var shift: f32 = 0;
    if (isOn(d.state.offsets)) {
        const p, const q, const r = points[0..3].*;
        const twice = (q.x - p.x) * (r.y - p.y) - (r.x - p.x) * (q.y - p.y);
        const dz1: f64 = q.z - p.z;
        const dz2: f64 = r.z - p.z;
        const slope = if (twice == 0) 0 else @max(@abs((dz1 * (r.y - p.y) - dz2 * (q.y - p.y)) / twice), @abs((dz2 * (q.x - p.x) - dz1 * (r.x - p.x)) / twice));
        shift = @floatCast(d.state.offset_factor * slope + d.state.offset_units / 16777216.0);
    }
    for (2..n) |i| try d.push(points[0], points[i - 1], points[i], front, shift, d.inside);
}

fn drawLine(d: *Drawing, from: u32, to: u32) Allocator.Error!void {
    if (!try d.begin(&.{ d.vertex(from), d.vertex(to) })) return;
    const a = d.vertex(from);
    const b = d.vertex(to);
    for (a[0..4], b[0..4]) |x, y| if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
    var start: f32 = 0;
    var end: f32 = 1;
    for (0..planes) |plane| {
        const x = distance(plane, a);
        const y = distance(plane, b);
        if (x < 0 and y < 0) return;
        if (x < 0) start = @max(start, x / (x - y));
        if (y < 0) end = @min(end, x / (x - y));
    }
    if (start > end) return;
    const p = try d.project(try d.between(a, b, start));
    const q = try d.project(try d.between(a, b, end));
    const half = @max(1, @round(d.state.line_width)) / 2;
    const steep = @abs(q.y - p.y) > @abs(q.x - p.x);
    const dx: f64 = if (steep) half else 0;
    const dy: f64 = if (steep) 0 else half;
    var corners: [4]Point = .{ p, p, q, q };
    for (&corners, [_]f64{ -1, 1, 1, -1 }) |*c, sign| {
        c.x += dx * sign;
        c.y += dy * sign;
    }
    try d.push(corners[0], corners[1], corners[2], true, 0, d.bounds);
    try d.push(corners[0], corners[2], corners[3], true, 0, d.bounds);
}

fn drawPoint(d: *Drawing, v: []const f32) Allocator.Error!void {
    if (!try d.begin(&.{v})) return;
    if (!(v[3] > 0)) return;
    for (v[0..3]) |x| if (!(@abs(x) <= v[3])) return;
    const size = std.math.clamp(v[4], 0, 1024);
    if (!(size > 0)) return;
    const p = try d.project(v);
    const half: f64 = size / 2;
    var corners: [4]Point = @splat(p);
    for (&corners, [_][2]f64{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |*c, sign| {
        c.x += half * sign[0];
        c.y += half * sign[1];
    }
    d.sprite = .{ @floatCast(p.x - half), @floatCast(p.y - half), size };
    defer d.sprite = null;
    try d.push(corners[0], corners[1], corners[2], true, 0, d.bounds);
    try d.push(corners[0], corners[2], corners[3], true, 0, d.bounds);
}

const across: @Vector(lanes, i32) = .{ 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3 };
const upward: @Vector(lanes, i32) = .{ 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3 };

const Edge = struct {
    dx: i64,
    dy: i64,
    x: i64,
    y: i64,
    bias: i64,

    fn init(a: [2]i64, b: [2]i64) Edge {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        return .{ .dx = dx, .dy = dy, .x = a[0], .y = a[1], .bias = if (dy < 0 or (dy == 0 and dx < 0)) 0 else 1 };
    }

    fn at(e: Edge, x: Edges, y: Edges) Edges {
        return @as(Edges, @splat(e.dx)) * (y - @as(Edges, @splat(e.y))) - @as(Edges, @splat(e.dy)) * (x - @as(Edges, @splat(e.x)));
    }
};

fn compare(func: i32, a: V, b: V) Mask {
    return switch (func & 7) {
        0 => @splat(false),
        1 => a < b,
        2 => a == b,
        3 => a <= b,
        4 => a > b,
        5 => a != b,
        6 => a >= b,
        else => @splat(true),
    };
}

fn push(d: *Drawing, a: Point, second: Point, third: Point, front: bool, shift: f32, bounds: Rect) Allocator.Error!void {
    var b = second;
    var c = third;
    const fixed = struct {
        fn of(p: Point) [2]i64 {
            return .{ @intFromFloat(@round(std.math.clamp(p.x, -1e6, 1e6) * 256)), @intFromFloat(@round(std.math.clamp(p.y, -1e6, 1e6) * 256)) };
        }
    }.of;
    const pa = fixed(a);
    var pb = fixed(b);
    var pc = fixed(c);
    var area = (pb[0] - pa[0]) * (pc[1] - pa[1]) - (pb[1] - pa[1]) * (pc[0] - pa[0]);
    if (area == 0) return;
    if (area < 0) {
        std.mem.swap(Point, &b, &c);
        std.mem.swap([2]i64, &pb, &pc);
        area = -area;
    }
    const left: i32 = @intCast(@max(bounds.left, @divFloor(@min(pa[0], pb[0], pc[0]), 256)));
    const bottom: i32 = @intCast(@max(bounds.bottom, @divFloor(@min(pa[1], pb[1], pc[1]), 256)));
    const right: i32 = @intCast(@min(bounds.right, @divFloor(@max(pa[0], pb[0], pc[0]), 256) + 1));
    const top: i32 = @intCast(@min(bounds.top, @divFloor(@max(pa[1], pb[1], pc[1]), 256) + 1));
    if (left >= right or bottom >= top) return;
    d.pixels += @as(u64, @intCast(right - left)) * @as(u64, @intCast(top - bottom));
    const box: Rect = .{ .left = left, .bottom = bottom, .right = right, .top = top };
    d.grid = d.grid.with(.of(box));
    try d.pieces.append(d.arena, .{
        .points = .{ a, b, c },
        .corners = .{ pa, pb, pc },
        .area = area,
        .bounds = box,
        .front = front,
        .shift = shift,
        .sprite = d.sprite,
        .provoking = d.provoking,
    });
}

fn fill(worker: *Worker, machine: *Machine, piece: *const Piece, corner: [2]i32) void {
    const d = worker.d;
    const a, const b, const c = piece.points;
    const pa, const pb, const pc = piece.corners;
    const left = @max(piece.bounds.left, corner[0]);
    const right = @min(piece.bounds.right, corner[0] + tile);
    const bottom = @max(piece.bounds.bottom, corner[1]);
    const top = @min(piece.bounds.top, corner[1] + tile);
    const edges = [3]Edge{ .init(pb, pc), .init(pc, pa), .init(pa, pb) };
    const whole: V = @splat(@floatFromInt(piece.area));
    const p = d.program;
    const stage = &p.stages[1];
    const regs = machine.regs;
    const s = &d.state;
    const tests_depth = isOn(s.depth_test) and d.depth.len > 0;
    const early = tests_depth and !isOn(s.stencil_test) and !stage.discards and !stage.writes_depth;
    regs[stage.facing] = @splat(if (piece.front) 1 else 0);

    var y = bottom & ~@as(i32, 3);
    while (y < top) : (y += 4) {
        const py = upward + @as(@Vector(lanes, i32), @splat(y));
        const fy: Edges = @as(Edges, py) * @as(Edges, @splat(256)) + @as(Edges, @splat(128));
        const in_rows = both(py >= @as(@Vector(lanes, i32), @splat(bottom)), py < @as(@Vector(lanes, i32), @splat(top)));
        var x = left & ~@as(i32, 3);
        while (x < right) : (x += 4) {
            const px = across + @as(@Vector(lanes, i32), @splat(x));
            const fx: Edges = @as(Edges, px) * @as(Edges, @splat(256)) + @as(Edges, @splat(128));
            var cover = both(in_rows, both(px >= @as(@Vector(lanes, i32), @splat(left)), px < @as(@Vector(lanes, i32), @splat(right))));
            var weights: [3]V = undefined;
            for (edges, &weights) |e, *w| {
                const v = e.at(fx, fy);
                cover = both(cover, v >= @as(Edges, @splat(e.bias)));
                w.* = @as(V, @floatFromInt(v)) / whole;
            }
            if (!@reduce(.Or, cover)) continue;
            const wb = weights[1];
            const wc = weights[2];
            var z = @max(@as(V, @splat(0)), @min(@as(V, @splat(1)), @as(V, @splat(a.z + piece.shift)) + wb * @as(V, @splat(b.z - a.z)) + wc * @as(V, @splat(c.z - a.z))));
            if (early) {
                cover = both(cover, compare(int(s.depth_func), z, d.depthsAt(x, y, cover)));
                if (!@reduce(.Or, cover)) continue;
            }
            const w = @as(V, @splat(a.w)) + wb * @as(V, @splat(b.w - a.w)) + wc * @as(V, @splat(c.w - a.w));
            for (p.varyings.items, a.values, b.values, c.values, 0..) |r, va, vb, vc, i| {
                regs[r.to] = if (r.is_flat) @splat(piece.provoking[i]) else (@as(V, @splat(va)) + wb * @as(V, @splat(vb - va)) + wc * @as(V, @splat(vc - va))) / w;
            }
            const cx = @as(V, @floatFromInt(px)) + @as(V, @splat(0.5));
            const cy = @as(V, @floatFromInt(py)) + @as(V, @splat(0.5));
            regs[stage.coordinates..][0..4].* = .{ cx, cy, z, w };
            if (piece.sprite) |q| {
                regs[stage.point] = (cx - @as(V, @splat(q[0]))) / @as(V, @splat(q[2]));
                regs[stage.point + 1] = @as(V, @splat(1)) - (cy - @as(V, @splat(q[1]))) / @as(V, @splat(q[2]));
            }
            for (p.outputs.items) |o| @memset(regs[o.reg..][0..o.type.size()], @splat(0));
            if (stage.writes_depth) regs[stage.fragment_depth] = z;
            machine.run(stage.code.items);
            if (stage.writes_depth) z = @max(@as(V, @splat(0)), @min(@as(V, @splat(1)), regs[stage.fragment_depth]));
            cover = both(cover, machine.kept);
            if (!@reduce(.Or, cover)) continue;
            worker.passed += d.write(regs, x, y, cover, z, piece.front, tests_depth);
        }
    }
}

fn depthsAt(d: *const Drawing, x: i32, y: i32, cover: Mask) V {
    const values = std.mem.bytesAsSlice(f32, d.depth);
    var out: [lanes]f32 = @splat(0);
    const on: [lanes]bool = cover;
    for (&out, on, 0..) |*o, k, i| if (k) {
        o.* = values[d.at(x, y, i)];
    };
    return out;
}

fn at(d: *const Drawing, x: i32, y: i32, i: usize) usize {
    return (@as(usize, @intCast(y)) + i / 4) * @as(usize, @intCast(d.width)) + @as(usize, @intCast(x)) + i % 4;
}

fn updated(op: f64, old: u8, ref: u8) u8 {
    return switch (int(op)) {
        0 => 0,
        0x1E01 => ref,
        0x1E02 => old +| 1,
        0x1E03 => old -| 1,
        0x150A => ~old,
        0x8507 => old +% 1,
        0x8508 => old -% 1,
        else => old,
    };
}

fn factor(kind: f64, source: Color, target: Color, fixed: Color) Color {
    const one: Color = @splat(1);
    return switch (int(kind)) {
        0 => @splat(0),
        1 => one,
        0x300 => source,
        0x301 => one - source,
        0x302 => @splat(source[3]),
        0x303 => @splat(1 - source[3]),
        0x304 => @splat(target[3]),
        0x305 => @splat(1 - target[3]),
        0x306 => target,
        0x307 => one - target,
        0x308 => blk: {
            var f: Color = @splat(@min(source[3], 1 - target[3]));
            f[3] = 1;
            break :blk f;
        },
        0x8001 => fixed,
        0x8002 => one - fixed,
        0x8003 => @splat(fixed[3]),
        else => @splat(1 - fixed[3]),
    };
}

fn combine(equation: f64, a: Color, b: Color) Color {
    return switch (int(equation)) {
        0x800A => a - b,
        0x800B => b - a,
        0x8007 => @min(a, b),
        0x8008 => @max(a, b),
        else => a + b,
    };
}

fn blended(s: *const State, source: Color, target: Color, fixed: Color) Color {
    const plain = [2]bool{ s.equations[0] < 0x8007 or s.equations[0] > 0x8008, s.equations[1] < 0x8007 or s.equations[1] > 0x8008 };
    const one: Color = @splat(1);
    var mixed = combine(s.equations[0], source * (if (plain[0]) factor(s.factors[0], source, target, fixed) else one), target * (if (plain[0]) factor(s.factors[1], source, target, fixed) else one));
    mixed[3] = combine(s.equations[1], source * (if (plain[1]) factor(s.factors[2], source, target, fixed) else one), target * (if (plain[1]) factor(s.factors[3], source, target, fixed) else one))[3];
    return mixed;
}

fn paint(d: *const Drawing, regs: []const V, t: Target, o: Program.Output, part: usize, on: [lanes]bool, x: i32, y: i32) void {
    const s = &d.state;
    const zero: Color = @splat(0);
    const one: Color = @splat(1);
    const scale: Color = @splat(255);
    const is_whole = o.type.base != .float;
    if (is_whole != (t.format == .whole)) return;
    var channels: [4][lanes]f32 = .{ @splat(0), @splat(0), @splat(0), @splat(1) };
    for (0..o.type.rows) |i| channels[i] = regs[o.reg + part * o.type.rows + i];
    var fixed: Color = undefined;
    inline for (0..4) |i| fixed[i] = @floatCast(s.blend_color[i]);
    const size = t.format.size();
    for (on, 0..) |covered, i| {
        if (!covered) continue;
        const to = d.at(x, y, i);
        if ((to + 1) * size > t.data.len) continue;
        var source: Color = .{ channels[0][i], channels[1][i], channels[2][i], channels[3][i] };
        switch (t.format) {
            .bytes, .srgb => {
                source = @select(f32, source > zero, @select(f32, source < one, source, one), zero);
                if (isOn(s.blend)) source = @max(zero, @min(one, blended(s, source, Texture.load(t.format, t.data, to), fixed)));
                if (t.format == .srgb) for (0..3) |k| {
                    const c: [4]f32 = source;
                    var e = c;
                    e[k] = Texture.encode(c[k]);
                    source = e;
                };
                const bytes: [4]u8 = @as(@Vector(4, u8), @intFromFloat(@round(source * scale)));
                for (t.data[to * 4 ..][0..4], bytes, 0..) |*p, v, k| if (t.channels >> @intCast(k) & 1 != 0) {
                    p.* = v;
                };
            },
            .wide, .whole => {
                if (isOn(s.blend) and t.format == .wide) source = blended(s, source, Texture.load(.wide, t.data, to), fixed);
                const words: [4]u32 = @bitCast(source);
                for (std.mem.bytesAsSlice(u32, t.data[to * 16 ..][0..16]), words, 0..) |*p, v, k| if (t.channels >> @intCast(k) & 1 != 0) {
                    p.* = v;
                };
            },
            .depth => {},
        }
    }
}

fn write(d: *const Drawing, regs: []const V, x: i32, y: i32, cover: Mask, z: V, front: bool, tests_depth: bool) u32 {
    var passed: u32 = 0;
    const s = &d.state;
    const depths = std.mem.bytesAsSlice(f32, d.depth);
    var on: [lanes]bool = cover;
    const deep: [lanes]f32 = z;
    const stencils = isOn(s.stencil_test) and d.stencil.len > 0;
    const how = s.stencils[if (front) 0 else 1];
    for (&on, 0..) |*covered, i| {
        if (!covered.*) continue;
        covered.* = false;
        const to = d.at(x, y, i);
        const passes = !tests_depth or compare(int(s.depth_func), @splat(deep[i]), @splat(depths[to]))[0];
        if (stencils) {
            const read: u8 = @truncate(@as(u32, @bitCast(int(how.read))));
            const change: u8 = @truncate(@as(u32, @bitCast(int(how.write))));
            const ref: u8 = @intCast(std.math.clamp(int(how.ref), 0, 255));
            const old = d.stencil[to];
            const accepted = compare(int(how.func), @splat(@floatFromInt(ref & read)), @splat(@floatFromInt(old & read)))[0];
            const new = updated(if (!accepted) how.fail else if (!passes) how.depth_fail else how.pass, old, ref);
            d.stencil[to] = (old & ~change) | (new & change);
            if (!accepted) continue;
        }
        if (!passes) continue;
        if (tests_depth and isOn(s.depth_mask)) depths[to] = deep[i];
        covered.* = true;
        passed += 1;
    }
    for (d.program.outputs.items) |o| for (0..@max(1, o.type.len)) |part| if (d.targets[o.location + part]) |t| d.paint(regs, t, o, part, on, x, y);
    return passed;
}
