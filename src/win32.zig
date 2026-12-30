//! What Windows does differently. There is no window yet, so that only screenshots work.

const std = @import("std");
const windows = std.os.windows;
const Canvas = @import("Canvas.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Buffer = struct {
    memory: []u32,
    width: u32,
    height: u32,
    /// Which state of the window it shows.
    content: u32 = 0,
    top_content: u32 = 0,
    chrome_content: u32 = 0,

    pub fn pixels(b: *Buffer) []u32 {
        return b.memory;
    }
};

pub const Window = struct {
    events: std.ArrayList(platform.Event) = .empty,
    width: u32,
    height: u32,
    scale: u32 = 1,

    pub fn open(_: Allocator, _: Io, _: *const std.process.Environ.Map, _: u32, _: u32) !*Window {
        return error.NoDisplay;
    }

    // Without an open window, nothing can call these.

    pub fn close(_: *Window) void {
        unreachable;
    }

    pub fn setTitle(_: *Window, _: []const u8) !void {
        unreachable;
    }

    pub fn setCursor(_: *Window, _: platform.Cursor) !void {
        unreachable;
    }

    pub fn copy(_: *Window, _: []const u8) !void {
        unreachable;
    }

    pub fn paste(_: *Window) ![]const u8 {
        unreachable;
    }

    pub fn acquire(_: *Window) !?*Buffer {
        unreachable;
    }

    pub fn discard(_: *Window, _: *Buffer) void {
        unreachable;
    }

    pub fn present(_: *Window, _: *Buffer, _: Canvas.Rect) !void {
        unreachable;
    }

    pub fn flush(_: *Window) !void {
        unreachable;
    }

    pub fn waitForEvents(_: *Window, _: platform.Wake, _: i32, _: platform.Redraw) !void {
        unreachable;
    }
};

/// An event object, which stays set until someone clears it.
pub const Wake = struct {
    event: windows.HANDLE,

    pub fn init() error{SystemResources}!Wake {
        return .{ .event = CreateEventW(null, 1, 0, null) orelse return error.SystemResources };
    }

    pub fn deinit(w: Wake) void {
        _ = CloseHandle(w.event);
    }

    pub fn ring(w: Wake) void {
        _ = SetEvent(w.event);
    }

    pub fn clear(w: Wake) void {
        _ = ResetEvent(w.event);
    }

    /// Returns whether there is a signal. Without a limit it waits forever.
    pub fn wait(w: Wake, limit_ms: ?u31) bool {
        const infinite = 0xFFFFFFFF;
        return WaitForSingleObject(w.event, limit_ms orelse infinite) == 0;
    }
};

const Region = []align(std.heap.page_size_min) u8;

pub fn reserve(size: usize) Allocator.Error!Region {
    const start = VirtualAlloc(null, size, mem_reserve, page_noaccess) orelse return error.OutOfMemory;
    return @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(start)))[0..size];
}

pub fn commit(memory: Region) Allocator.Error!void {
    if (VirtualAlloc(memory.ptr, memory.len, mem_commit, page_readwrite) == null) return error.OutOfMemory;
}

pub fn release(region: Region) void {
    _ = VirtualFree(region.ptr, 0, mem_release);
}

const mem_commit = 0x1000;
const mem_reserve = 0x2000;
const mem_release = 0x8000;
const page_noaccess = 0x01;
const page_readwrite = 0x04;

extern "kernel32" fn CreateEventW(attributes: ?*anyopaque, manual_reset: c_int, initial_state: c_int, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn ResetEvent(event: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn VirtualAlloc(address: ?*anyopaque, size: usize, kind: u32, protection: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn VirtualFree(address: *anyopaque, size: usize, kind: u32) callconv(.winapi) c_int;
