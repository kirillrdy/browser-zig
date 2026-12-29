const std = @import("std");
const Allocator = std.mem.Allocator;

const Picture = @This();

width: u32,
height: u32,
depth: u4,
half_x: u1,
half_y: u1,
count: u2,
planes: [3]Plane,

pub const Plane = struct {
    memory: []align(64) u16 = &.{},
    origin: [*]u16 = undefined,
    stride: usize = 0,
    width: u32 = 0,
    height: u32 = 0,

    pub const border = 32;
    const margin = 4;

    fn init(gpa: Allocator, width: u32, height: u32) Allocator.Error!Plane {
        const stride = std.mem.alignForward(usize, width, 128) + 2 * border;
        const rows = std.mem.alignForward(usize, height, 128) + 2 * margin;
        const memory = try gpa.alignedAlloc(u16, .@"64", stride * rows);
        return .{ .memory = memory, .origin = memory[margin * stride + border ..].ptr, .stride = stride, .width = width, .height = height };
    }

    pub fn at(p: *const Plane, x: usize, y: usize) [*]u16 {
        return p.origin + y * p.stride + x;
    }

    pub fn row(p: *const Plane, y: usize) []u16 {
        return p.at(0, y)[0..p.width];
    }

    pub fn surround(p: *const Plane, width: usize, height: usize, value: u16) void {
        const rows = [_][*]u16{ p.origin - 2 * p.stride, p.origin - p.stride, p.at(0, height), p.at(0, height + 1) };
        for (rows) |r| @memset((r - 2)[0 .. width + 4], value);
        for (0..height) |y| {
            const r = p.at(0, y);
            @memset((r - 2)[0..2], value);
            @memset(r[width..][0..2], value);
        }
    }
};

pub fn init(gpa: Allocator, width: u32, height: u32, depth: u4, half_x: u1, half_y: u1, count: u2) Allocator.Error!Picture {
    var p: Picture = .{ .width = width, .height = height, .depth = depth, .half_x = half_x, .half_y = half_y, .count = count, .planes = @splat(.{}) };
    errdefer p.deinit(gpa);
    for (p.planes[0..count], 0..) |*plane, i| {
        plane.* = if (i == 0) try .init(gpa, width, height) else try .init(gpa, (width + half_x) >> half_x, (height + half_y) >> half_y);
    }
    return p;
}

pub fn like(gpa: Allocator, p: *const Picture, width: u32) Allocator.Error!Picture {
    return init(gpa, width, p.height, p.depth, p.half_x, p.half_y, p.count);
}

pub fn halves(p: *const Picture, plane: usize) [2]u1 {
    return if (plane > 0) .{ p.half_x, p.half_y } else .{ 0, 0 };
}

pub fn deinit(p: *Picture, gpa: Allocator) void {
    for (&p.planes) |*plane| {
        gpa.free(plane.memory);
        plane.* = .{};
    }
}
