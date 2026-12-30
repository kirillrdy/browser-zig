//! What differs between operating systems: the window, and a way to wake up the main thread.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const is_darwin = builtin.os.tag == .macos;
pub const is_windows = builtin.os.tag == .windows;
/// PulseAudio is the only sound server so far.
pub const has_sound = !is_darwin and !is_windows;
const win32 = @import("win32.zig");
const winsock = @import("winsock.zig");
const backend = if (is_darwin) @import("cocoa.zig") else if (is_windows) win32 else @import("wayland.zig");
pub const Window = backend.Window;
pub const Buffer = backend.Buffer;

pub const Event = union(enum) {
    resize,
    frame,
    close,
    pointer_move: struct { x: f32, y: f32 },
    pointer_leave,
    /// Keys and buttons have the codes of Linux.
    button: struct { code: u32, pressed: bool },
    scroll: f32,
    key: struct { code: u32, pressed: bool },
    modifiers: Modifiers,
    keyboard_leave,
    repeat_info: struct { rate: u32, delay_ms: u32 },
};

pub const Modifiers = struct {
    shift: bool = false,
    /// Either of the control and the command key
    ctrl: bool = false,
    alt: bool = false,
    /// The command key of macOS, which scripts call meta
    command: bool = false,
};

pub const Cursor = enum(u32) { default = 1, pointer = 4, text = 9 };

/// How far a click of the mouse wheel scrolls
pub const pixels_per_click = 90;

/// Handles the events so far and draws. macOS keeps control while the user resizes the window, so that
/// waiting for events has to call this meanwhile.
pub const Redraw = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) anyerror!void,

    pub fn run(redraw: ?Redraw, failure: *?anyerror) void {
        const r = redraw orelse return;
        if (failure.* != null) return;
        r.call(r.context) catch |err| {
            failure.* = err;
        };
    }
};

/// Only the user may read these. On Windows, the folder of the user already sees to that.
pub const private_file: std.Io.File.Permissions = if (is_windows) .default_file else .fromMode(0o600);
pub const private_dir: std.Io.Dir.Permissions = if (is_windows) .default_dir else .fromMode(0o700);

/// Where the stack of this thread ends, if that is known. Nothing beyond it can be read.
pub fn stackTop() usize {
    return if (is_windows) @intFromPtr(std.os.windows.teb().NtTib.StackBase) else std.math.maxInt(usize);
}

/// Sends even small pieces of data without waiting for more.
pub fn sendAtOnce(socket: std.Io.net.Socket.Handle) void {
    if (is_windows) return winsock.sendAtOnce(socket);
    posix.setsockopt(socket, posix.IPPROTO.TCP, posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch {};
}

/// What the browser should use instead of `io` for files and the network, and tests instead of `std.testing.io`.
pub fn ioOver(io: std.Io) std.Io {
    return if (is_windows) winsock.wrap(io) else io;
}

pub const testing_io = ioOver(std.testing.io);

/// A signal that any thread can give, and that others can wait for.
pub const Wake = if (is_windows) win32.Wake else PosixWake;

const PosixWake = struct {
    in: posix.fd_t,
    out: posix.fd_t,

    pub fn init() error{SystemResources}!Wake {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
            return .{ .in = @intCast(rc), .out = @intCast(rc) };
        }
        var fds: [2]posix.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.SystemResources;
        const nonblocking: c_int = @bitCast(posix.O{ .NONBLOCK = true });
        for (fds) |fd| {
            _ = std.c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
            _ = std.c.fcntl(fd, posix.F.SETFL, nonblocking);
        }
        return .{ .in = fds[0], .out = fds[1] };
    }

    pub fn deinit(w: Wake) void {
        _ = posix.system.close(w.in);
        if (w.out != w.in) _ = posix.system.close(w.out);
    }

    /// A full pipe is as good as a signal, so that failures do not matter.
    pub fn ring(w: Wake) void {
        _ = posix.system.write(w.out, std.mem.asBytes(&@as(u64, 1)), 8);
    }

    pub fn clear(w: Wake) void {
        var buffer: [512]u8 = undefined;
        while (true) {
            const n = posix.system.read(w.in, &buffer, buffer.len);
            // An eventfd gives everything at once.
            if (posix.errno(n) != .SUCCESS or n < buffer.len) return;
        }
    }

    /// Returns whether there is a signal. Without a limit it waits forever.
    pub fn wait(w: Wake, limit_ms: ?u31) bool {
        var fds = [_]posix.pollfd{.{ .fd = w.in, .events = posix.POLL.IN, .revents = 0 }};
        return (posix.poll(&fds, limit_ms orelse -1) catch 0) > 0;
    }
};

const Region = []align(std.heap.page_size_min) u8;

/// Takes addresses without memory behind them.
pub fn reserve(size: usize) std.mem.Allocator.Error!Region {
    if (is_windows) return win32.reserve(size);
    return posix.mmap(null, size, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch error.OutOfMemory;
}

/// Makes a part of a reserved region usable. It starts out as zeros.
pub fn commit(memory: Region) std.mem.Allocator.Error!void {
    if (is_windows) return win32.commit(memory);
    if (posix.errno(posix.system.mprotect(memory.ptr, memory.len, .{ .READ = true, .WRITE = true })) != .SUCCESS) return error.OutOfMemory;
}

pub fn release(region: Region) void {
    if (is_windows) return win32.release(region);
    posix.munmap(region);
}

/// Memory at a multiple of its own size. The allocators of Zig cannot do that on Windows.
pub fn allocAligned(gpa: std.mem.Allocator, comptime size: usize) std.mem.Allocator.Error![]align(size) u8 {
    if (is_windows) return @alignCast(try win32.allocAligned(size));
    return gpa.alignedAlloc(u8, .fromByteUnits(size), size);
}

pub fn freeAligned(gpa: std.mem.Allocator, comptime size: usize, memory: []align(size) u8) void {
    if (is_windows) return win32.release(memory);
    gpa.free(memory);
}

test Wake {
    const wake: Wake = try .init();
    defer wake.deinit();
    try std.testing.expect(!wake.wait(0));
    for (0..100) |_| wake.ring();
    try std.testing.expect(wake.wait(0));
    try std.testing.expect(wake.wait(null));
    wake.clear();
    try std.testing.expect(!wake.wait(0));
}

test reserve {
    const size = 64 << 10;
    const region = try reserve(4 * size);
    defer release(region);
    try commit(region[0..size]);
    try commit(@alignCast(region[size..][0..size]));
    region[2 * size - 1] = 7;
    try std.testing.expectEqual(0, region[0]);
    try std.testing.expectEqual(7, region[2 * size - 1]);
}

test {
    _ = backend;
}

test allocAligned {
    const size = 256 << 10;
    var blocks: [8][]align(size) u8 = undefined;
    for (&blocks) |*b| b.* = try allocAligned(std.testing.allocator, size);
    for (blocks) |b| {
        b[0] = 1;
        b[size - 1] = 2;
    }
    for (blocks) |b| freeAligned(std.testing.allocator, size, b);
}
