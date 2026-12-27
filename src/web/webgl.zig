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
    compiler.compile(try b.string(vm, c.arg(1))) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadShader => return b.text(vm, compiler.lexer.message),
    };
    return .null;
}

fn describe(vm: *Vm, name: []const u8, t: Compiler.Type, at: u32) Error!Value {
    var single = t;
    single.len = 0;
    return .object(try vm.newArray(&.{ try b.text(vm, name), try b.text(vm, single.name()), .int(@intCast(t.len)), .int(@intCast(at)), .int(@intCast(single.size())) }));
}

pub fn link(vm: *Vm, c: *const Call) Error!Value {
    const p = try Program.create(vm.gpa, .{ try b.string(vm, c.arg(0)), try b.string(vm, c.arg(1)) });
    if (p.message.len > 0) {
        defer p.destroy(vm.gpa);
        return b.text(vm, p.message);
    }
    const o = try vm.newObjectWith(null, .platform);
    o.data = .{ .host = .{ .class = &program_class, .ptr = p } };
    const attributes = try vm.newArray(&.{});
    const uniforms = try vm.newArray(&.{});
    const result = try vm.newArray(&.{ .object(o), .object(attributes), .object(uniforms), .int(@intCast(p.size)) });
    for (p.attributes.items, 0..) |x, i| try vm.put(attributes, .int(@intCast(i)), try describe(vm, x.name, x.type, 0));
    for (p.uniforms.items, 0..) |x, i| try vm.put(uniforms, .int(@intCast(i)), try describe(vm, x.name, x.type, x.at));
    return .object(result);
}

fn textureFrom(vm: *Vm, v: Value) Error!?Texture {
    if (!v.isObject()) return null;
    const info = floatsOf(f64, try vm.get(v, .int(0)));
    if (info.len < 8) return null;
    const wraps = [_]Texture.Wrap{ .repeat, .clamp, .mirror };
    const n: u32 = @intFromFloat(info[1]);
    var t: Texture = .{
        .is_cube = info[0] != 0,
        .levels = n,
        .width = @intFromFloat(info[2]),
        .height = @intFromFloat(info[3]),
        .wrap = .{ wraps[@intFromFloat(info[6])], wraps[@intFromFloat(info[7])] },
    };
    const smaller: u32 = @intFromFloat(info[4]);
    t.smooth = info[5] == 0x2601;
    t.shrink_smooth = smaller == 0x2601 or smaller == 0x2701 or smaller == 0x2703;
    t.mipmap = switch (smaller) {
        0x2700, 0x2701 => .nearest,
        0x2702, 0x2703 => .linear,
        else => .none,
    };
    var at: i32 = 1;
    for (0..if (t.is_cube) 6 else 1) |face| for (0..n) |level| {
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
        .arena = a,
        .temporary = .init(vm.gpa),
        .program = p,
        .state = undefined,
        .buffers = @splat(""),
        .indices = bytesOf(c.arg(8)),
        .color = bytesOf(c.arg(5)),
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
    if (d.color.len < pixels * 4) d.color = &.{};
    if (d.stencil.len < pixels) d.stencil = &.{};
    const values = try a.alloc(f32, p.size);
    @memset(values, 0);
    const given = floatsOf(f32, c.arg(2));
    for (values[0..@min(values.len, given.len)], given[0..@min(values.len, given.len)]) |*to, from| to.* = from;
    for (&d.buffers, 0..) |*x, i| x.* = bytesOf(try vm.get(c.arg(3), .int(@intCast(i))));
    const textures = try a.alloc(?Texture, 32);
    for (textures, 0..) |*t, i| t.* = try textureFrom(vm, try vm.get(c.arg(4), .int(@intCast(i))));
    d.textures = textures;
    try d.run(values);
    return .undefined;
}

pub fn clear(vm: *Vm, c: *const Call) Error!Value {
    const values = floatsOf(f64, c.arg(1));
    if (values.len < 18) return .undefined;
    const width: usize = @intFromFloat(values[0]);
    const kind = try vm.toInt32(c.arg(2));
    const bytes = bytesOf(c.arg(0));
    const size: usize = if (kind == 2) 1 else 4;
    var row: usize = @intFromFloat(values[3]);
    const left: usize = @intFromFloat(values[2]);
    const right: usize = @intFromFloat(values[4]);
    const top: usize = @intFromFloat(values[5]);
    if (right <= left or top * width * size > bytes.len) return .undefined;
    while (row < top) : (row += 1) {
        const line = bytes[(row * width + left) * size .. (row * width + right) * size];
        switch (kind) {
            0 => {
                var color: [4]u8 = undefined;
                for (&color, 0..) |*x, i| x.* = @intFromFloat(@round(std.math.clamp(values[6 + i], 0, 1) * 255));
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

fn spread(x: u32, comptime bits: u5) u8 {
    const most: u32 = (1 << bits) - 1;
    return @intCast(((x & most) * 255 + most / 2) / most);
}

pub fn unpack(vm: *Vm, c: *const Call) Error!Value {
    const from = bytesOf(c.arg(0));
    const width: usize = try vm.toUint32(c.arg(1));
    const height: usize = try vm.toUint32(c.arg(2));
    const format = try vm.toUint32(c.arg(3));
    const kind = try vm.toUint32(c.arg(4));
    const row_size: usize = try vm.toUint32(c.arg(5));
    const flip = c.arg(6).truthy();
    const premultiply = c.arg(7).truthy();
    const channels: usize = switch (format) {
        0x1908 => 4,
        0x1907 => 3,
        0x190A => 2,
        else => 1,
    };
    const size: usize = if (kind == 0x1401) channels else 2;
    const array, const out = try newBytes(vm, width * height * 4);
    if (width == 0 or height == 0 or from.len < row_size * (height - 1) + width * size) return array;
    for (0..height) |y| {
        const line = from[y * row_size ..][0 .. width * size];
        const to = out[(if (flip) height - 1 - y else y) * width * 4 ..][0 .. width * 4];
        for (0..width) |x| {
            const p = to[x * 4 ..][0..4];
            const s = line[x * size ..];
            if (size == 2 and kind != 0x1401) {
                const v: u32 = std.mem.readInt(u16, s[0..2], .little);
                p.* = switch (kind) {
                    0x8033 => .{ spread(v >> 12, 4), spread(v >> 8, 4), spread(v >> 4, 4), spread(v, 4) },
                    0x8034 => .{ spread(v >> 11, 5), spread(v >> 6, 5), spread(v >> 1, 5), spread(v, 1) },
                    else => .{ spread(v >> 11, 5), spread(v >> 5, 6), spread(v, 5), 255 },
                };
            } else p.* = switch (format) {
                0x1908 => s[0..4].*,
                0x1907 => .{ s[0], s[1], s[2], 255 },
                0x190A => .{ s[0], s[0], s[0], s[1] },
                0x1909 => .{ s[0], s[0], s[0], 255 },
                else => .{ 0, 0, 0, s[0] },
            };
            if (premultiply) for (p[0..3]) |*v| {
                v.* = @intCast((@as(u32, v.*) * p[3] + 127) / 255);
            };
        }
    }
    return array;
}

pub fn restrict(vm: *Vm, c: *const Call) Error!Value {
    const bytes = bytesOf(c.arg(0));
    const format = try vm.toUint32(c.arg(1));
    for (std.mem.bytesAsSlice([4]u8, bytes[0 .. bytes.len / 4 * 4])) |*p| switch (format) {
        0x1907 => p[3] = 255,
        0x1909 => p.* = .{ p[0], p[0], p[0], 255 },
        0x190A => p.* = .{ p[0], p[0], p[0], p[3] },
        0x1906 => p.* = .{ 0, 0, 0, p[3] },
        else => {},
    };
    return .undefined;
}

pub fn shrink(vm: *Vm, c: *const Call) Error!Value {
    const from = bytesOf(c.arg(0));
    const width: usize = try vm.toUint32(c.arg(1));
    const height: usize = try vm.toUint32(c.arg(2));
    const w = @max(1, width / 2);
    const h = @max(1, height / 2);
    const array, const out = try newBytes(vm, w * h * 4);
    if (from.len < width * height * 4) return array;
    for (0..h) |y| for (0..w) |x| for (0..4) |k| {
        var total: u32 = 2;
        for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |o| {
            total += from[(@min(height - 1, y * 2 + o[1]) * width + @min(width - 1, x * 2 + o[0])) * 4 + k];
        }
        out[(y * w + x) * 4 + k] = @intCast(total / 4);
    };
    return array;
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
