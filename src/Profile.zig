const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Engine = @import("web/Engine.zig");

const Cache = @import("net/Cache.zig");

const platform = @import("platform.zig");

const Profile = @This();

data: ?[]const u8 = null,
cookies: ?[]const u8 = null,
cache: ?[]const u8 = null,

pub fn at(a: Allocator, folder: []const u8) Allocator.Error!Profile {
    return .{
        .data = folder,
        .cookies = try std.fs.path.join(a, &.{ folder, "cookies" }),
        .cache = try std.fs.path.join(a, &.{ folder, "cache" }),
    };
}

pub fn ofUser(a: Allocator, environ: *const Environ.Map) Allocator.Error!Profile {
    if (platform.is_windows) return .at(a, try std.fs.path.join(a, &.{ environ.get("LOCALAPPDATA") orelse return .{}, "browser-zig" }));
    const data = try folderOf(a, environ, "XDG_DATA_HOME", ".local/share") orelse return .{};
    return .{
        .data = data,
        .cookies = try std.fs.path.join(a, &.{ data, "cookies" }),
        .cache = try folderOf(a, environ, "XDG_CACHE_HOME", ".cache"),
    };
}

fn folderOf(a: Allocator, environ: *const Environ.Map, name: []const u8, usual: []const u8) Allocator.Error!?[]const u8 {
    if (environ.get(name)) |base| if (std.fs.path.isAbsolute(base)) return try std.fs.path.join(a, &.{ base, "browser-zig" });
    return try std.fs.path.join(a, &.{ environ.get("HOME") orelse return null, usual, "browser-zig" });
}

pub fn open(p: Profile, e: *Engine) void {
    e.cookies.path = p.cookies;
    e.cookies.load() catch |err| {
        std.log.err("cannot read {s}: {s}", .{ p.cookies.?, @errorName(err) });
        e.cookies.path = null;
    };
    if (p.data) |path| e.data.store.start(path) catch |err| std.log.err("cannot keep site data in {s}: {s}", .{ path, @errorName(err) });
}

pub fn openCache(p: Profile, gpa: Allocator, io: std.Io) ?*Cache {
    const path = p.cache orelse return null;
    return Cache.open(gpa, io, path) catch |err| {
        std.log.err("cannot keep a cache in {s}: {s}", .{ path, @errorName(err) });
        return null;
    };
}

pub fn save(e: *Engine) void {
    e.cookies.save() catch |err| std.log.err("cannot write {s}: {s}", .{ e.cookies.path.?, @errorName(err) });
}
