const std = @import("std");
const Allocator = std.mem.Allocator;
const Compiler = @import("Compiler.zig");
const V = @import("lane.zig").V;

const Program = @This();

pub const Uniform = struct { name: []const u8, type: Compiler.Type, at: u32, regs: [2]?u16 };
pub const Attribute = struct { name: []const u8, type: Compiler.Type, reg: u16, location: ?u32 };
pub const Varying = struct { from: u16, to: u16, is_flat: bool };
pub const Output = struct { name: []const u8, reg: u16, type: Compiler.Type, location: u32 };
pub const Member = struct { name: []const u8, type: Compiler.Type, block: u32, offset: u32, array_stride: u32, matrix_stride: u32, by_rows: bool, regs: [2]?u16 };
pub const Block = struct { name: []const u8, size: u32, stages: [2]bool };

arena: std.heap.ArenaAllocator,
stages: [2]Compiler = undefined,
regs: [2][]V = undefined,
copies: [2][]V = .{ &.{}, &.{} },
uniforms: std.ArrayList(Uniform) = .empty,
attributes: std.ArrayList(Attribute) = .empty,
varyings: std.ArrayList(Varying) = .empty,
captures: std.ArrayList(u16) = .empty,
captured: std.ArrayList(Uniform) = .empty,
outputs: std.ArrayList(Output) = .empty,
members: std.ArrayList(Member) = .empty,
blocks: std.ArrayList(Block) = .empty,
size: u32 = 0,
message: []const u8 = "",

pub fn create(gpa: Allocator, sources: [2][]const u8, may_be_modern: bool, captures: []const []const u8) Allocator.Error!*Program {
    const p = try gpa.create(Program);
    p.* = .{ .arena = .init(gpa) };
    errdefer p.destroy(gpa);
    p.link(sources, may_be_modern, captures) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadShader => {},
    };
    return p;
}

pub fn destroy(p: *Program, gpa: Allocator) void {
    p.arena.deinit();
    gpa.destroy(p);
}

fn addUniform(p: *Program, name: []const u8, t: Compiler.Type, regs: [2]?u16) Allocator.Error!void {
    const a = p.arena.allocator();
    const r = t.record orelse {
        try p.uniforms.append(a, .{ .name = name, .type = t, .at = p.size, .regs = regs });
        p.size += @intCast(t.size());
        return;
    };
    var from: u16 = 0;
    for (0..@max(1, t.len)) |i| for (r.fields) |f| {
        const path = if (t.len > 0) try std.fmt.allocPrint(a, "{s}[{d}].{s}", .{ name, i, f.name }) else try std.fmt.allocPrint(a, "{s}.{s}", .{ name, f.name });
        try p.addUniform(path, f.type, .{ if (regs[0]) |x| x + from else null, if (regs[1]) |x| x + from else null });
        from += @intCast(f.type.size());
    };
}

fn isSame(a: Compiler.Type, b: Compiler.Type) bool {
    if (a.base != b.base or a.cols != b.cols or a.rows != b.rows or a.len != b.len) return false;
    const x = a.record orelse return true;
    const y = b.record.?;
    if (x.fields.len != y.fields.len) return false;
    for (x.fields, y.fields) |f, g| if (!std.mem.eql(u8, f.name, g.name) or !isSame(f.type, g.type)) return false;
    return true;
}

fn addMembers(p: *Program, prefix: []const u8, r: *const Compiler.Record, start: u32, by_rows: bool, block: u32, regs: [2]?u16, adds: bool) Allocator.Error!struct { u32, u32 } {
    const a = p.arena.allocator();
    var offset = start;
    var alignment: u32 = 16;
    var reg: u16 = 0;
    for (r.fields) |f| {
        const rows_first = f.by_rows or by_rows;
        const name = if (!adds) "" else if (prefix.len == 0) f.name else try std.fmt.allocPrint(a, "{s}.{s}", .{ prefix, f.name });
        const count = @max(1, f.type.len);
        const each: u16 = @intCast(f.type.size() / count);
        const here: [2]?u16 = .{ if (regs[0]) |x| x + reg else null, if (regs[1]) |x| x + reg else null };
        if (f.type.record) |inner| {
            offset = std.mem.alignForward(u32, offset, 16);
            for (0..count) |i| {
                const path = if (f.type.len == 0 or !adds) name else try std.fmt.allocPrint(a, "{s}[{d}]", .{ name, i });
                const from: u16 = @intCast(i * each);
                const end, _ = try p.addMembers(path, inner, offset, rows_first, block, .{ if (here[0]) |x| x + from else null, if (here[1]) |x| x + from else null }, adds);
                offset = std.mem.alignForward(u32, end, 16);
            }
        } else {
            const vectors: u32 = if (f.type.cols == 1) 1 else if (rows_first) f.type.rows else f.type.cols;
            const parts: u32 = if (f.type.cols == 1) f.type.rows else if (rows_first) f.type.cols else f.type.rows;
            const is_wide = f.type.len > 0 or f.type.cols > 1;
            const own: u32 = if (is_wide or parts > 2) 16 else parts * 4;
            alignment = @max(alignment, own);
            offset = std.mem.alignForward(u32, offset, own);
            const stride = vectors * 16;
            if (adds) try p.members.append(a, .{ .name = name, .type = f.type, .block = block, .offset = offset, .array_stride = if (f.type.len > 0) stride else 0, .matrix_stride = if (f.type.cols > 1) 16 else 0, .by_rows = rows_first and f.type.cols > 1, .regs = here });
            offset += if (is_wide) stride * count else parts * 4;
        }
        reg += @intCast(f.type.size());
    }
    return .{ offset, alignment };
}

fn addBlock(p: *Program, g: Compiler.Global, regs: [2]?u16) Allocator.Error!void {
    const a = p.arena.allocator();
    const r = g.type.record.?;
    const each: u16 = @intCast(g.type.size() / @max(1, g.type.len));
    for (0..@max(1, g.type.len)) |i| {
        const from: u16 = @intCast(i * each);
        const index: u32 = @intCast(p.blocks.items.len);
        const end, _ = try p.addMembers(if (g.is_named) g.name else "", r, 0, false, index, .{ if (regs[0]) |x| x + from else null, if (regs[1]) |x| x + from else null }, true);
        try p.blocks.append(a, .{
            .name = if (g.type.len > 0) try std.fmt.allocPrint(a, "{s}[{d}]", .{ g.name, i }) else g.name,
            .size = std.mem.alignForward(u32, end, 16),
            .stages = .{ regs[0] != null, regs[1] != null },
        });
    }
}

pub fn copiesOf(p: *Program, stage: usize, count: usize) Allocator.Error![]V {
    const wanted = p.regs[stage].len * count;
    if (p.copies[stage].len < wanted) p.copies[stage] = try p.arena.allocator().alloc(V, wanted);
    return p.copies[stage];
}

fn link(p: *Program, sources: [2][]const u8, may_be_modern: bool, captures: []const []const u8) error{ OutOfMemory, BadShader }!void {
    const a = p.arena.allocator();
    for (&p.stages, &p.regs, sources, 0..) |*s, *regs, source, i| {
        s.* = .init(a, i == 1);
        s.may_be_modern = may_be_modern;
        s.compile(source) catch |err| {
            p.message = s.lexer.message;
            return err;
        };
        regs.* = try a.alloc(V, s.next + 4);
        s.prepare(regs.*);
    }
    if (p.stages[0].modern != p.stages[1].modern) return p.fail("Versions of linked shaders have to match.", .{});
    const vertex, const fragment = .{ p.stages[0].globals.items, p.stages[1].globals.items };
    for (vertex) |g| switch (g.storage) {
        .attribute => if (g.used) try p.attributes.append(a, .{ .name = g.name, .type = g.type, .reg = g.reg, .location = g.location }),
        .uniform => {
            const other = find(fragment, g.name, .uniform);
            if (other) |o| if (!isSame(o.type, g.type)) return p.fail("Types of uniform '{s}' differ between VERTEX and FRAGMENT shaders.", .{g.name});
            if (g.used or (other != null and other.?.used)) try p.addUniform(g.name, g.type, .{ g.reg, if (other) |o| o.reg else null });
        },
        .varying, .output => {},
        .block => {
            const other = find(fragment, g.name, .block);
            if (other) |o| if (!isSame(o.type, g.type) or o.is_named != g.is_named) return p.fail("Interface block '{s}' differs between VERTEX and FRAGMENT shaders.", .{g.name});
            try p.addBlock(g, .{ g.reg, if (other) |o| o.reg else null });
        },
    };
    for (fragment) |g| switch (g.storage) {
        .attribute => {},
        .block => if (find(vertex, g.name, .block) == null) try p.addBlock(g, .{ null, g.reg }),
        .output => try p.outputs.append(a, .{ .name = g.name, .reg = g.reg, .type = g.type, .location = g.location orelse 0 }),
        .uniform => if (find(vertex, g.name, .uniform) == null and g.used) try p.addUniform(g.name, g.type, .{ null, g.reg }),
        .varying => {
            const from = find(vertex, g.name, .varying) orelse {
                if (g.used) return p.fail("FRAGMENT varying {s} does not match any VERTEX varying", .{g.name});
                continue;
            };
            if (!isSame(from.type, g.type) or from.is_flat != g.is_flat) return p.fail("Types of varying '{s}' differ between VERTEX and FRAGMENT shaders.", .{g.name});
            for (0..g.type.size()) |i| try p.varyings.append(a, .{ .from = @intCast(from.reg + i), .to = @intCast(g.reg + i), .is_flat = g.is_flat });
        },
    };
    const stage = &p.stages[1];
    if (!stage.modern) try p.outputs.append(a, .{ .name = "gl_FragColor", .reg = stage.output, .type = .{ .rows = 4 }, .location = 0 });
    var taken: [4]bool = @splat(false);
    for (p.outputs.items) |o| for (0..@max(1, o.type.len)) |i| {
        if (o.location + i >= 4) return p.fail("Output '{s}' does not fit in the available draw buffers.", .{o.name});
        if (taken[o.location + i]) return p.fail("Fragment outputs must have different locations.", .{});
        taken[o.location + i] = true;
    };
    if (p.varyings.items.len > 64) return p.fail("Too many varyings.", .{});
    for (captures, 0..) |name, n| {
        for (captures[0..n]) |other| if (std.mem.eql(u8, name, other)) return p.fail("Two transform feedback varyings specify the same output variable ({s}).", .{name});
        const open = std.mem.findScalar(u8, name, '[');
        const special: ?Uniform = if (std.mem.eql(u8, name, "gl_Position")) .{ .name = name, .type = .{ .rows = 4 }, .at = p.stages[0].position, .regs = @splat(null) } else if (std.mem.eql(u8, name, "gl_PointSize")) .{ .name = name, .type = .{}, .at = p.stages[0].point_size, .regs = @splat(null) } else null;
        var found = special orelse blk: {
            const g = find(vertex, name[0 .. open orelse name.len], .varying) orelse return p.fail("Transform feedback varying {s} does not exist in the vertex shader.", .{name});
            if (g.type.record != null) return p.fail("Transform feedback varying {s} is a structure.", .{name});
            break :blk Uniform{ .name = name, .type = g.type, .at = g.reg, .regs = @splat(null) };
        };
        if (special == null) if (open) |from| {
            const index = std.fmt.parseInt(u32, name[from + 1 .. @max(from + 1, name.len - 1)], 10) catch found.type.len;
            if (index >= found.type.len) return p.fail("Transform feedback varying {s} does not exist in the vertex shader.", .{name});
            found.type.len = 0;
            found.at += @intCast(index * found.type.size());
        };
        try p.captured.append(a, found);
        for (0..found.type.size()) |i| try p.captures.append(a, @intCast(found.at + i));
    }
    if (p.captures.items.len > 64) return p.fail("Too many transform feedback components.", .{});
    var slots: usize = 0;
    for (p.attributes.items) |x| slots += x.type.cols;
    if (slots > 16) return p.fail("Too many attributes.", .{});
}

fn fail(p: *Program, comptime format: []const u8, args: anytype) error{ OutOfMemory, BadShader } {
    p.message = try std.fmt.allocPrint(p.arena.allocator(), format ++ "\n", args);
    return error.BadShader;
}

fn find(list: []const Compiler.Global, name: []const u8, storage: Compiler.Storage) ?Compiler.Global {
    for (list) |g| if (g.storage == storage and std.mem.eql(u8, g.name, name)) return g;
    return null;
}
