const std = @import("std");
const Allocator = std.mem.Allocator;

const Frame = @This();

refs: std.atomic.Value(u32) = .init(1),
gpa: Allocator,
width: u32,
height: u32,
data: []align(64) u8,
motion: []align(16) u8,
planes: [3]Plane,
colors: Colors = .{},

pub const Plane = struct {
    data: [*]u8,
    stride: usize,
    width: u32,
    height: u32,
};

pub const Colors = struct {
    matrix: enum { unknown, bt601, bt709, bt2020 } = .unknown,
    full_range: bool = false,
};

pub fn create(gpa: Allocator, width: u32, height: u32, motion_size: usize) Allocator.Error!*Frame {
    const f = try gpa.create(Frame);
    errdefer gpa.destroy(f);
    const w = std.mem.alignForward(usize, width, 64);
    const h = std.mem.alignForward(usize, height, 64);
    const data = try gpa.alignedAlloc(u8, .@"64", w * h * 3 / 2);
    errdefer gpa.free(data);
    const motion = try gpa.alignedAlloc(u8, .@"16", motion_size);
    f.* = .{ .gpa = gpa, .width = width, .height = height, .data = data, .motion = motion, .planes = undefined };
    f.crop(0, 0, width, height);
    return f;
}

pub fn crop(f: *Frame, x: u32, y: u32, width: u32, height: u32) void {
    const w = std.mem.alignForward(usize, f.width, 64);
    const h = std.mem.alignForward(usize, f.height, 64);
    const chroma = f.data[w * h ..];
    const half_width = (width + 1) / 2;
    const half_height = (height + 1) / 2;
    const at = y / 2 * (w / 2) + x / 2;
    f.planes = .{
        .{ .data = f.data.ptr + y * w + x, .stride = w, .width = width, .height = height },
        .{ .data = chroma.ptr + at, .stride = w / 2, .width = half_width, .height = half_height },
        .{ .data = chroma.ptr + w * h / 4 + at, .stride = w / 2, .width = half_width, .height = half_height },
    };
    f.width = width;
    f.height = height;
}

pub fn retain(f: *Frame) *Frame {
    _ = f.refs.fetchAdd(1, .monotonic);
    return f;
}

pub fn release(f: *Frame) void {
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    const gpa = f.gpa;
    gpa.free(f.data);
    gpa.free(f.motion);
    gpa.destroy(f);
}
