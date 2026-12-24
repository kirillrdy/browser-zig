//! Function types by structure, so that comparing two of any module is comparing indices.
const std = @import("std");
const Allocator = std.mem.Allocator;
const FuncType = @import("code.zig").FuncType;
const ValType = @import("code.zig").ValType;

const Types = @This();

gpa: Allocator,
map: std.ArrayHashMapUnmanaged(FuncType, void, Context, true) = .empty,

const Context = struct {
    pub fn hash(_: Context, t: FuncType) u32 {
        var h: std.hash.Wyhash = .init(t.params.len);
        h.update(@ptrCast(t.params));
        h.update(@ptrCast(t.results));
        return @truncate(h.final());
    }
    pub fn eql(_: Context, a: FuncType, b: FuncType, _: usize) bool {
        return std.mem.eql(ValType, a.params, b.params) and std.mem.eql(ValType, a.results, b.results);
    }
};

pub fn deinit(t: *Types) void {
    for (t.map.keys()) |k| {
        t.gpa.free(k.params);
        t.gpa.free(k.results);
    }
    t.map.deinit(t.gpa);
}

pub fn intern(t: *Types, f: FuncType) Allocator.Error!u32 {
    if (t.map.getIndex(f)) |i| return @intCast(i);
    const params = try t.gpa.dupe(ValType, f.params);
    errdefer t.gpa.free(params);
    const results = try t.gpa.dupe(ValType, f.results);
    errdefer t.gpa.free(results);
    try t.map.put(t.gpa, .{ .params = params, .results = results }, {});
    return @intCast(t.map.count() - 1);
}

pub fn get(t: *const Types, i: u32) FuncType {
    return t.map.keys()[i];
}
