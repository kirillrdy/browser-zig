const std = @import("std");
const Canvas = @import("../Canvas.zig");
const Compiler = @import("../gl/Compiler.zig");
const Drawing = @import("../gl/Drawing.zig");
const Program = @import("../gl/Program.zig");
const Texture = @import("../gl/Texture.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const canvas = @import("canvas.zig");
const typed_array = js.typed_array;
const Allocator = std.mem.Allocator;
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;

const program_class: js.object.HostClass = .{ .name = "WebGLProgram", .finalize = finalize };

fn finalize(o: *Object, gpa: Allocator) void {
    const p: *Program = @ptrCast(@alignCast(o.data.host.ptr.?));
    p.destroy(gpa);
}

fn bytesOf(v: Value) []u8 {
    return typed_array.bytesOf(v) orelse &.{};
}

fn floatsOf(comptime T: type, v: Value) []align(1) const T {
    const bytes = bytesOf(v);
    return std.mem.bytesAsSlice(T, bytes[0 .. bytes.len / @sizeOf(T) * @sizeOf(T)]);
}

pub fn check(vm: *Vm, c: *const Call) Error!Value {
    var arena: std.heap.ArenaAllocator = .init(vm.gpa);
    defer arena.deinit();
    var compiler: Compiler = .init(arena.allocator(), c.arg(0).truthy());
    compiler.may_be_modern = c.arg(2).truthy();
    compiler.compile(try b.string(vm, c.arg(1))) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadShader => return b.text(vm, compiler.lexer.message),
    };
    return .null;
}

fn describe(vm: *Vm, name: []const u8, t: Compiler.Type, rest: []const f64) Error!Value {
    const list = try vm.newArray(&.{ try b.text(vm, name), try b.text(vm, t.element().name()), .int(@intCast(t.len)), .int(@intCast(t.element().size())) });
    for (rest, 4..) |x, i| try vm.put(list, .int(@intCast(i)), .number(x));
    return .object(list);
}

pub fn link(vm: *Vm, c: *const Call) Error!Value {
    var names: std.ArrayList([]const u8) = .empty;
    const wanted = try vm.toUint32(try vm.getNamed(c.arg(3), "length"));
    for (0..@min(64, wanted)) |i| try names.append(b.scratch(vm), try b.string(vm, try vm.get(c.arg(3), .int(@intCast(i)))));
    const p = try Program.create(vm.gpa, .{ try b.string(vm, c.arg(0)), try b.string(vm, c.arg(1)) }, c.arg(2).truthy(), names.items);
    if (p.message.len > 0) {
        defer p.destroy(vm.gpa);
        return b.text(vm, p.message);
    }
    const o = try vm.newObjectWith(null, .platform);
    o.data = .{ .host = .{ .class = &program_class, .ptr = p } };
    var lists: [6]*Object = undefined;
    for (&lists) |*l| l.* = try vm.newArray(&.{});
    const result = try vm.newArray(&.{ .object(o), .int(@intCast(p.size)), .from(p.stages[1].modern), .object(lists[0]), .object(lists[1]), .object(lists[2]), .object(lists[3]), .object(lists[4]), .object(lists[5]) });
    for (p.attributes.items, 0..) |x, i| try vm.put(lists[0], .int(@intCast(i)), try describe(vm, x.name, x.type, &.{ if (x.location) |n| @floatFromInt(n) else -1, @floatFromInt(x.type.cols), if (x.type.base == .float) 0 else if (x.type.base == .int) 1 else 2 }));
    for (p.uniforms.items, 0..) |x, i| try vm.put(lists[1], .int(@intCast(i)), try describe(vm, x.name, x.type, &.{@floatFromInt(x.at)}));
    for (p.members.items, 0..) |x, i| try vm.put(lists[2], .int(@intCast(i)), try describe(vm, x.name, x.type, &.{ @floatFromInt(x.block), @floatFromInt(x.offset), @floatFromInt(x.array_stride), @floatFromInt(x.matrix_stride), if (x.by_rows) 1 else 0 }));
    for (p.blocks.items, 0..) |x, i| try vm.put(lists[3], .int(@intCast(i)), .object(try vm.newArray(&.{ try b.text(vm, x.name), .int(@intCast(x.size)), .from(x.stages[0]), .from(x.stages[1]) })));
    for (p.outputs.items, 0..) |x, i| try vm.put(lists[4], .int(@intCast(i)), try describe(vm, x.name, x.type, &.{@floatFromInt(x.location)}));
    for (p.captured.items, 0..) |x, i| try vm.put(lists[5], .int(@intCast(i)), try describe(vm, x.name, x.type, &.{}));
    return .object(result);
}

fn small(vm: *Vm, v: Value) Error!u32 {
    return @min(1 << 14, try vm.toUint32(v));
}

fn formatFrom(vm: *Vm, v: Value) Error!Texture.Format {
    return @fromBackingInt(@as(@typeInfo(Texture.Format).@"enum".tag_type, @intCast(@min(4, try vm.toUint32(v)))));
}

fn textureFrom(vm: *Vm, v: Value) Error!?Texture {
    if (!v.isObject()) return null;
    const info = floatsOf(f64, try vm.get(v, .int(0)));
    if (info.len < 15) return null;
    var whole: [15]u32 = undefined;
    for (&whole, info[0..15]) |*to, x| to.* = @intFromFloat(std.math.clamp(x, 0, 1 << 20));
    const wraps = [_]Texture.Wrap{ .repeat, .clamp, .mirror };
    var t: Texture = .{
        .shape = ([_]Texture.Shape{ .flat, .cube, .volume, .layers })[whole[0] & 3],
        .levels = @min(whole[1], Texture.max_levels),
        .width = whole[2],
        .height = whole[3],
        .wrap = .{ wraps[whole[6] % 3], wraps[whole[7] % 3], wraps[whole[8] % 3] },
        .depth = whole[9],
        .format = ([_]Texture.Format{ .bytes, .srgb, .wide, .whole, .depth })[whole[10] % 5],
        .comparison = whole[11],
        .seamless = whole[12] != 0,
        .lowest = @floatCast(info[13]),
        .highest = @floatCast(info[14]),
    };
    if (t.levels == 0 or t.width == 0 or t.height == 0 or t.depth == 0) return null;
    const smaller = whole[4];
    t.smooth = whole[5] == 0x2601;
    t.shrink_smooth = smaller == 0x2601 or smaller == 0x2701 or smaller == 0x2703;
    t.mipmap = switch (smaller) {
        0x2700, 0x2701 => .nearest,
        0x2702, 0x2703 => .linear,
        else => .none,
    };
    var at: i32 = 1;
    for (0..if (t.shape == .cube) 6 else 1) |face| for (0..t.levels) |level| {
        t.faces[face][level] = bytesOf(try vm.get(v, .int(at)));
        at += 1;
    };
    return t;
}

pub fn draw(vm: *Vm, c: *const Call) Error!Value {
    const p: *Program = @ptrCast(@alignCast(b.hostPointer(c.arg(0), &program_class) orelse return .undefined));
    var arena: std.heap.ArenaAllocator = .init(vm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Drawing = .{
        .io = b.pageOf(vm).engine.io,
        .arena = a,
        .temporary = .init(vm.gpa),
        .program = p,
        .state = undefined,
        .buffers = @splat(""),
        .indices = bytesOf(c.arg(8)),
        .targets = @splat(null),
        .depth = &.{},
        .stencil = bytesOf(c.arg(7)),
        .textures = &.{},
    };
    defer d.temporary.deinit();
    const state = bytesOf(c.arg(1));
    if (state.len < @sizeOf(Drawing.State)) return .undefined;
    @memcpy(std.mem.asBytes(&d.state), state[0..@sizeOf(Drawing.State)]);
    const pixels: usize = @intFromFloat(d.state.size[0] * d.state.size[1]);
    const depth = bytesOf(c.arg(6));
    if (pixels == 0) return .undefined;
    if (depth.len >= pixels * 4) d.depth = @alignCast(depth);
    if (d.stencil.len < pixels) d.stencil = &.{};
    for (&d.targets, 0..) |*t, i| {
        const v = try vm.get(c.arg(5), .int(@intCast(i)));
        if (!v.isObject()) continue;
        t.* = .{ .data = bytesOf(try vm.get(v, .int(0))), .format = try formatFrom(vm, try vm.get(v, .int(1))), .channels = @truncate(try vm.toUint32(try vm.get(v, .int(2)))) };
    }
    const values = try a.alloc(f32, p.size);
    @memset(values, 0);
    const given = bytesOf(c.arg(2));
    const n = @min(given.len, values.len * 4);
    @memcpy(std.mem.sliceAsBytes(values)[0..n], given[0..n]);
    for (&d.buffers, 0..) |*x, i| x.* = bytesOf(try vm.get(c.arg(3), .int(@intCast(i))));
    const textures = try a.alloc(?Texture, 32);
    for (textures, 0..) |*t, i| t.* = try textureFrom(vm, try vm.get(c.arg(4), .int(@intCast(i))));
    d.textures = textures;
    const blocks = try a.alloc([]const u8, p.blocks.items.len);
    for (blocks, 0..) |*x, i| x.* = bytesOf(try vm.get(c.arg(9), .int(@intCast(i))));
    d.blocks = blocks;
    try d.run(values);
    const captured: Value = if (p.captures.items.len == 0) .null else blk: {
        const array: Value = .object(try typed_array.newArray(vm, .uint8, d.captured.items.len * 4));
        @memcpy(bytesOf(array), std.mem.sliceAsBytes(d.captured.items));
        break :blk array;
    };
    return .object(try vm.newArray(&.{ .number(@floatFromInt(d.passed)), .number(@floatFromInt(d.primitives)), captured }));
}

pub fn clear(vm: *Vm, c: *const Call) Error!Value {
    const values = floatsOf(f64, c.arg(1));
    if (values.len < 18) return .undefined;
    const width: usize = @intFromFloat(values[0]);
    const kind = try vm.toInt32(c.arg(2));
    const bytes = bytesOf(c.arg(0));
    const size: usize = if (kind == 2) 1 else if (kind == 3 or kind == 4) 16 else 4;
    var row: usize = @intFromFloat(values[3]);
    const left: usize = @intFromFloat(values[2]);
    const right: usize = @intFromFloat(values[4]);
    const top: usize = @intFromFloat(values[5]);
    if (right <= left or top * width * size > bytes.len) return .undefined;
    while (row < top) : (row += 1) {
        const line = bytes[(row * width + left) * size .. (row * width + right) * size];
        switch (kind) {
            3, 4 => {
                var words: [4]u32 = undefined;
                for (&words, values[6..10]) |*w, x| w.* = if (kind == 3) @bitCast(@as(f32, @floatCast(x))) else @truncate(@as(u64, @bitCast(@as(i64, @intFromFloat(std.math.clamp(x, -2147483648, 4294967295))))));
                for (std.mem.bytesAsSlice([4]u32, line)) |*pixel| for (0..4) |i| if (values[10 + i] != 0) {
                    pixel[i] = words[i];
                };
            },
            0, 5 => {
                var color: [4]u8 = undefined;
                for (&color, 0..) |*x, i| {
                    const v: f32 = @floatCast(std.math.clamp(values[6 + i], 0, 1));
                    x.* = @intFromFloat(@round((if (kind == 5 and i < 3) Texture.encode(v) else v) * 255));
                }
                const masks = values[10..14];
                const whole = masks[0] != 0 and masks[1] != 0 and masks[2] != 0 and masks[3] != 0;
                if (whole) @memset(std.mem.bytesAsSlice([4]u8, line), color) else for (std.mem.bytesAsSlice([4]u8, line)) |*pixel| for (pixel, color, 0..) |*x, y, i| if (masks[i] != 0) {
                    x.* = y;
                };
            },
            1 => @memset(std.mem.bytesAsSlice([4]u8, line), @bitCast(@as(f32, @floatCast(values[14])))),
            else => {
                const change: u8 = @intFromFloat(values[16]);
                const new: u8 = @intFromFloat(values[15]);
                for (line) |*x| x.* = (x.* & ~change) | (new & change);
            },
        }
    }
    return .undefined;
}

fn newBytes(vm: *Vm, n: usize) Error!struct { Value, []u8 } {
    const array: Value = .object(try typed_array.newArray(vm, .uint8, n));
    return .{ array, bytesOf(array) };
}

fn newTexels(vm: *Vm, format: Texture.Format, n: usize) Error!struct { Value, []u8 } {
    const array: Value = .object(switch (format) {
        .bytes, .srgb => try typed_array.newArray(vm, .uint8, n * 4),
        .wide => try typed_array.newArray(vm, .float32, n * 4),
        .whole => try typed_array.newArray(vm, .uint32, n * 4),
        .depth => try typed_array.newArray(vm, .float32, n),
    });
    return .{ array, bytesOf(array) };
}

fn store(format: Texture.Format, data: []u8, index: usize, color: [4]f32) void {
    const to = data[index * format.size() ..][0..format.size()];
    switch (format) {
        .bytes, .srgb => for (to, color, 0..) |*x, v, i| {
            const clamped = if (v > 0) @min(v, 1) else 0;
            x.* = @intFromFloat(@round((if (format == .srgb and i < 3) Texture.encode(clamped) else clamped) * 255));
        },
        .wide, .whole => @memcpy(to, std.mem.asBytes(&color)),
        .depth => @memcpy(to, std.mem.asBytes(&color[0])),
    }
}

fn tinyFloat(bits: u32, comptime mantissa: u5) f32 {
    const fraction: f32 = @floatFromInt(bits & ((1 << mantissa) - 1));
    const exponent: i32 = @intCast(bits >> mantissa & 31);
    const most: f32 = 1 << mantissa;
    if (exponent == 31) return if (fraction == 0) std.math.inf(f32) else std.math.nan(f32);
    if (exponent == 0) return std.math.ldexp(fraction / most, -14);
    return std.math.ldexp(1 + fraction / most, exponent - 15);
}

fn part(x: u32, shift: u5, comptime bits: u5) f32 {
    const most: u32 = (1 << bits) - 1;
    return @as(f32, @floatFromInt(x >> shift & most)) / @as(f32, @floatFromInt(most));
}

fn unitSize(kind: u32) usize {
    return switch (kind) {
        0x1400, 0x1401 => 1,
        0x1402, 0x1403, 0x140B, 0x8D61 => 2,
        else => 4,
    };
}

fn component(kind: u32, s: []const u8, is_whole: bool) f32 {
    if (is_whole) return @bitCast(@as(i32, switch (kind) {
        0x1400 => @as(i8, @bitCast(s[0])),
        0x1401 => s[0],
        0x1402 => std.mem.readInt(i16, s[0..2], .little),
        0x1403 => std.mem.readInt(u16, s[0..2], .little),
        else => std.mem.readInt(i32, s[0..4], .little),
    }));
    return switch (kind) {
        0x1400 => @max(-1, @as(f32, @floatFromInt(@as(i8, @bitCast(s[0])))) / 127),
        0x1401 => @as(f32, @floatFromInt(s[0])) / 255,
        0x1403 => @as(f32, @floatFromInt(std.mem.readInt(u16, s[0..2], .little))) / 65535,
        0x1405 => @floatCast(@as(f64, @floatFromInt(std.mem.readInt(u32, s[0..4], .little))) / 4294967295),
        0x140B, 0x8D61 => @as(f16, @bitCast(std.mem.readInt(u16, s[0..2], .little))),
        else => @bitCast(std.mem.readInt(u32, s[0..4], .little)),
    };
}

fn wordsOf(kind: u32) ?usize {
    return switch (kind) {
        0x8033, 0x8034, 0x8363 => 2,
        0x8368, 0x8C3B, 0x8C3E, 0x84FA => 4,
        0x8DAD => 8,
        else => null,
    };
}

fn unpacked(kind: u32, s: []const u8, is_whole: bool) [4]f32 {
    const v: u32 = if (wordsOf(kind).? == 2) std.mem.readInt(u16, s[0..2], .little) else std.mem.readInt(u32, s[0..4], .little);
    return switch (kind) {
        0x8033 => .{ part(v, 12, 4), part(v, 8, 4), part(v, 4, 4), part(v, 0, 4) },
        0x8034 => .{ part(v, 11, 5), part(v, 6, 5), part(v, 1, 5), part(v, 0, 1) },
        0x8363 => .{ part(v, 11, 5), part(v, 5, 6), part(v, 0, 5), 1 },
        0x8368 => if (is_whole) .{ @bitCast(v & 1023), @bitCast(v >> 10 & 1023), @bitCast(v >> 20 & 1023), @bitCast(v >> 30) } else .{ part(v, 0, 10), part(v, 10, 10), part(v, 20, 10), part(v, 30, 2) },
        0x8C3B => .{ tinyFloat(v & 2047, 6), tinyFloat(v >> 11 & 2047, 6), tinyFloat(v >> 22, 5), 1 },
        0x8C3E => blk: {
            const by = std.math.ldexp(@as(f32, 1), @as(i32, @intCast(v >> 27)) - 24);
            break :blk .{ @as(f32, @floatFromInt(v & 511)) * by, @as(f32, @floatFromInt(v >> 9 & 511)) * by, @as(f32, @floatFromInt(v >> 18 & 511)) * by, 1 };
        },
        0x84FA => .{ @as(f32, @floatFromInt(v >> 8)) / 16777215, 0, 0, 1 },
        else => .{ @bitCast(v), 0, 0, 1 },
    };
}

pub fn unpack(vm: *Vm, c: *const Call) Error!Value {
    const from = bytesOf(c.arg(0));
    const width: usize = try small(vm, c.arg(1));
    const height: usize = try small(vm, c.arg(2));
    const format = try vm.toUint32(c.arg(3));
    const kind = try vm.toUint32(c.arg(4));
    const row_size: usize = try vm.toUint32(c.arg(5));
    const flip = c.arg(6).truthy();
    const premultiply = c.arg(7).truthy();
    const to = try formatFrom(vm, c.arg(8));
    const channels: usize = switch (format) {
        0x1908, 0x8D99 => 4,
        0x1907, 0x8D98 => 3,
        0x190A, 0x8227, 0x8228 => 2,
        else => 1,
    };
    const word = wordsOf(kind);
    const unit = unitSize(kind);
    const size = word orelse channels * unit;
    const array, const out = try newTexels(vm, to, width * height);
    if (width == 0 or height == 0 or from.len < row_size * (height - 1) + width * size) return array;
    const is_plain = kind == 0x1401 and !premultiply and (to == .bytes or to == .srgb);
    const is_whole = to == .whole;
    const one: f32 = if (is_whole) @bitCast(@as(i32, 1)) else 1;
    for (0..height) |y| {
        const line = from[y * row_size ..][0 .. width * size];
        const row = (if (flip) height - 1 - y else y) * width;
        if (is_plain) {
            for (std.mem.bytesAsSlice([4]u8, out[row * 4 ..][0 .. width * 4]), 0..) |*p, x| {
                const s = line[x * size ..];
                p.* = switch (format) {
                    0x1908 => s[0..4].*,
                    0x1907 => .{ s[0], s[1], s[2], 255 },
                    0x190A => .{ s[0], s[0], s[0], s[1] },
                    0x1909 => .{ s[0], s[0], s[0], 255 },
                    0x1906 => .{ 0, 0, 0, s[0] },
                    0x8227 => .{ s[0], s[1], 0, 255 },
                    else => .{ s[0], 0, 0, 255 },
                };
            }
            continue;
        }
        for (0..width) |x| {
            const s = line[x * size ..];
            var color: [4]f32 = .{ 0, 0, 0, one };
            if (word != null) color = unpacked(kind, s, is_whole) else for (0..channels) |i| {
                color[i] = component(kind, s[i * unit ..], is_whole);
            }
            switch (format) {
                0x190A => color = .{ color[0], color[0], color[0], color[1] },
                0x1909 => color = .{ color[0], color[0], color[0], 1 },
                0x1906 => color = .{ 0, 0, 0, color[0] },
                else => {},
            }
            if (premultiply) for (color[0..3]) |*v| {
                v.* *= color[3];
            };
            if (to == .depth) color[0] = if (color[0] > 0) @min(color[0], 1) else 0;
            if (to == .srgb) for (color[0..3]) |*v| {
                v.* = Texture.decode(v.*);
            };
            store(to, out, row + x, color);
        }
    }
    return array;
}

pub fn restrict(vm: *Vm, c: *const Call) Error!Value {
    const bytes = bytesOf(c.arg(0));
    const format = try vm.toUint32(c.arg(1));
    const to = try formatFrom(vm, c.arg(2));
    if (to == .depth or format == 0x1908 or format == 0x8D99) return .undefined;
    if (to == .bytes or to == .srgb) {
        for (std.mem.bytesAsSlice([4]u8, bytes[0 .. bytes.len / 4 * 4])) |*p| reduce(u8, p, format, 255);
    } else for (std.mem.bytesAsSlice([4]u32, bytes[0 .. bytes.len / 16 * 16])) |*p| {
        var words: [4]u32 = p.*;
        reduce(u32, &words, format, if (to == .whole) 1 else @bitCast(@as(f32, 1)));
        p.* = words;
    }
    return .undefined;
}

fn reduce(comptime T: type, p: *[4]T, format: u32, one: T) void {
    p.* = switch (format) {
        0x1907, 0x8D98 => .{ p[0], p[1], p[2], one },
        0x1909 => .{ p[0], p[0], p[0], one },
        0x190A => .{ p[0], p[0], p[0], p[3] },
        0x1906 => .{ 0, 0, 0, p[3] },
        0x8227, 0x8228 => .{ p[0], p[1], 0, one },
        0x1903, 0x8D94 => .{ p[0], 0, 0, one },
        else => p.*,
    };
}

pub fn shrink(vm: *Vm, c: *const Call) Error!Value {
    const from = bytesOf(c.arg(0));
    const width: usize = try small(vm, c.arg(1));
    const height: usize = try small(vm, c.arg(2));
    const depth: usize = try small(vm, c.arg(3));
    const format = try formatFrom(vm, c.arg(4));
    const is_volume = c.arg(5).truthy();
    const w = @max(1, width / 2);
    const h = @max(1, height / 2);
    const d = if (is_volume) @max(1, depth / 2) else depth;
    const array, const out = try newTexels(vm, format, w * h * d);
    if (from.len < width * height * depth * format.size() or format == .whole) return array;
    const deep: usize = if (is_volume) 2 else 1;
    for (0..d) |z| for (0..h) |y| for (0..w) |x| {
        var total: @Vector(4, f32) = @splat(0);
        for (0..deep) |k| for (0..2) |j| for (0..2) |i| {
            const at = (@min(depth - 1, z * deep + k) * height + @min(height - 1, y * 2 + j)) * width + @min(width - 1, x * 2 + i);
            total += Texture.load(format, from, at);
        };
        store(format, out, (z * h + y) * w + x, total / @as(@Vector(4, f32), @splat(@floatFromInt(deep * 4))));
    };
    return array;
}

pub fn blit(vm: *Vm, c: *const Call) Error!Value {
    const from = bytesOf(c.arg(0));
    const to = bytesOf(c.arg(1));
    const v = floatsOf(f64, c.arg(2));
    if (v.len < 16) return .undefined;
    const smooth = c.arg(3).truthy();
    const is_stencil = try vm.toUint32(c.arg(4)) == 5;
    const source = try formatFrom(vm, c.arg(4));
    const target = try formatFrom(vm, c.arg(5));
    const channels = try vm.toUint32(c.arg(6));
    var n: [16]i64 = undefined;
    for (&n, v[0..16]) |*o, x| o.* = @intFromFloat(std.math.clamp(x, -2147483648, 2147483647));
    const sw, const sh, const dw, const dh, const sx0, const sy0, const sx1, const sy1, const dx0, const dy0, const dx1, const dy1, const left, const bottom, const right, const top = n;
    if (dx0 == dx1 or dy0 == dy1 or sx0 == sx1 or sy0 == sy1) return .undefined;
    const pixels: [2]usize = .{ @intCast(@max(0, sw * sh)), @intCast(@max(0, dw * dh)) };
    if (from.len < pixels[0] * (if (is_stencil) 1 else source.size()) or to.len < pixels[1] * (if (is_stencil) 1 else target.size())) return .undefined;
    const kx = @as(f64, @floatFromInt(sx1 - sx0)) / @as(f64, @floatFromInt(dx1 - dx0));
    const ky = @as(f64, @floatFromInt(sy1 - sy0)) / @as(f64, @floatFromInt(dy1 - dy0));
    var y = @max(0, bottom, @min(dy0, dy1));
    while (y < @min(dh, top, @max(dy0, dy1))) : (y += 1) {
        const fy = @as(f64, @floatFromInt(sy0)) + (@as(f64, @floatFromInt(y - dy0)) + 0.5) * ky;
        if (!(fy >= 0 and fy < @as(f64, @floatFromInt(sh)))) continue;
        var x = @max(0, left, @min(dx0, dx1));
        while (x < @min(dw, right, @max(dx0, dx1))) : (x += 1) {
            const fx = @as(f64, @floatFromInt(sx0)) + (@as(f64, @floatFromInt(x - dx0)) + 0.5) * kx;
            if (!(fx >= 0 and fx < @as(f64, @floatFromInt(sw)))) continue;
            const at: usize = @intCast(y * dw + x);
            const near: usize = @as(usize, @intFromFloat(fy)) * @as(usize, @intCast(sw)) + @as(usize, @intFromFloat(fx));
            if (is_stencil) {
                to[at] = from[near];
                continue;
            }
            var color = Texture.load(source, from, near);
            if (smooth) {
                const px = @floor(fx - 0.5);
                const py = @floor(fy - 0.5);
                var corners: [4]@Vector(4, f32) = undefined;
                for (&corners, 0..) |*o, k| {
                    const cx: usize = @intFromFloat(std.math.clamp(px + @as(f64, @floatFromInt(k & 1)), 0, @as(f64, @floatFromInt(sw - 1))));
                    const cy: usize = @intFromFloat(std.math.clamp(py + @as(f64, @floatFromInt(k >> 1)), 0, @as(f64, @floatFromInt(sh - 1))));
                    o.* = Texture.load(source, from, cy * @as(usize, @intCast(sw)) + cx);
                }
                const tx: @Vector(4, f32) = @splat(@floatCast(fx - 0.5 - px));
                const ty: @Vector(4, f32) = @splat(@floatCast(fy - 0.5 - py));
                const above = corners[0] + (corners[1] - corners[0]) * tx;
                const below = corners[2] + (corners[3] - corners[2]) * tx;
                color = above + (below - above) * ty;
            }
            const old: [4]f32 = Texture.load(target, to, at);
            var new: [4]f32 = color;
            if (channels != 15) for (0..4) |k| {
                if (channels >> @intCast(k) & 1 == 0) new[k] = old[k];
            };
            store(target, to, at, new);
        }
    }
    return .undefined;
}

pub fn halve(_: *Vm, c: *const Call) Error!Value {
    const from = floatsOf(f32, c.arg(0));
    const to = bytesOf(c.arg(1));
    const n = @min(from.len, to.len / 2);
    for (from[0..n], std.mem.bytesAsSlice(u16, to[0 .. n * 2])) |x, *o| o.* = @bitCast(@as(f16, @floatCast(x)));
    return .undefined;
}

pub fn picture(vm: *Vm, c: *const Call) Error!Value {
    const n = b.nodeFrom(c.arg(0)) orelse return .null;
    const size, const pixels = try canvas.pixelsOf(n, b.scratch(vm)) orelse return .null;
    const array, const out = try newBytes(vm, pixels.len * 4);
    for (pixels, std.mem.bytesAsSlice([4]u8, out)) |pixel, *to| to.* = canvas.unpack(pixel);
    return .object(try vm.newArray(&.{ .int(@intCast(size[0])), .int(@intCast(size[1])), array }));
}

pub fn present(_: *Vm, c: *const Call) Error!Value {
    const n = b.nodeFrom(c.arg(0)) orelse return .undefined;
    const x = canvas.contextOf(n) orelse return .undefined;
    const from = std.mem.bytesAsSlice([4]u8, bytesOf(c.arg(1)));
    const has_alpha = c.arg(2).truthy();
    const premultiplied = c.arg(3).truthy();
    if (from.len != x.pixels.len) return .undefined;
    for (0..x.height) |y| {
        const line = from[(x.height - 1 - y) * x.width ..][0..x.width];
        for (line, x.pixels[y * x.width ..][0..x.width]) |p, *to| {
            to.* = if (!has_alpha)
                @as(u32, 0xFF) << 24 | @as(u32, p[0]) << 16 | @as(u32, p[1]) << 8 | p[2]
            else if (premultiplied)
                @as(u32, p[3]) << 24 | @as(u32, @min(p[0], p[3])) << 16 | @as(u32, @min(p[1], p[3])) << 8 | @min(p[2], p[3])
            else
                Canvas.pack(.{ .r = p[0], .g = p[1], .b = p[2], .a = p[3] });
        }
    }
    x.page.needs_paint = true;
    return .undefined;
}

pub fn frame(vm: *Vm, _: *const Call) Error!Value {
    return .number(@floatFromInt(b.engineOf(vm).frames));
}
