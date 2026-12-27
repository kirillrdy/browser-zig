const std = @import("std");
const Allocator = std.mem.Allocator;
const Compiler = @import("Compiler.zig");
const V = @import("lane.zig").V;

const Program = @This();

pub const Uniform = struct { name: []const u8, type: Compiler.Type, at: u32, regs: [2]?u16 };
pub const Attribute = struct { name: []const u8, type: Compiler.Type, reg: u16 };

arena: std.heap.ArenaAllocator,
stages: [2]Compiler = undefined,
regs: [2][]V = undefined,
uniforms: std.ArrayList(Uniform) = .empty,
attributes: std.ArrayList(Attribute) = .empty,
varyings: std.ArrayList([2]u16) = .empty,
size: u32 = 0,
message: []const u8 = "",

pub fn create(gpa: Allocator, sources: [2][]const u8) Allocator.Error!*Program {
    const p = try gpa.create(Program);
    p.* = .{ .arena = .init(gpa) };
    errdefer p.destroy(gpa);
    p.link(sources) catch |err| switch (err) {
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

fn link(p: *Program, sources: [2][]const u8) error{ OutOfMemory, BadShader }!void {
    const a = p.arena.allocator();
    for (&p.stages, &p.regs, sources, 0..) |*s, *regs, source, i| {
        s.* = .init(a, i == 1);
        s.compile(source) catch |err| {
            p.message = s.lexer.message;
            return err;
        };
        regs.* = try a.alloc(V, s.next + 4);
        s.prepare(regs.*);
    }
    const vertex, const fragment = .{ p.stages[0].globals.items, p.stages[1].globals.items };
    for (vertex) |g| switch (g.storage) {
        .attribute => if (g.used) try p.attributes.append(a, .{ .name = g.name, .type = g.type, .reg = g.reg }),
        .uniform => {
            const other = find(fragment, g.name, .uniform);
            if (other) |o| if (!isSame(o.type, g.type)) return p.fail("Types of uniform '{s}' differ between VERTEX and FRAGMENT shaders.", .{g.name});
            if (g.used or (other != null and other.?.used)) try p.addUniform(g.name, g.type, .{ g.reg, if (other) |o| o.reg else null });
        },
        .varying => {},
    };
    for (fragment) |g| switch (g.storage) {
        .attribute => {},
        .uniform => if (find(vertex, g.name, .uniform) == null and g.used) try p.addUniform(g.name, g.type, .{ null, g.reg }),
        .varying => {
            const from = find(vertex, g.name, .varying) orelse {
                if (g.used) return p.fail("FRAGMENT varying {s} does not match any VERTEX varying", .{g.name});
                continue;
            };
            if (!isSame(from.type, g.type)) return p.fail("Types of varying '{s}' differ between VERTEX and FRAGMENT shaders.", .{g.name});
            for (0..g.type.size()) |i| try p.varyings.append(a, .{ @intCast(from.reg + i), @intCast(g.reg + i) });
        },
    };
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
