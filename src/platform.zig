//! What differs between operating systems: the window, and a way to wake up the main thread.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const is_darwin = builtin.os.tag == .macos;
const backend = if (is_darwin) @import("cocoa.zig") else @import("wayland.zig");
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

/// Handles the events so far and draws. macOS keeps control while the user resizes the window, so that
/// waiting for events has to call this meanwhile.
pub const Redraw = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) anyerror!void,
};

/// A signal that any thread can give, and that `poll` can wait for.
pub const Wake = struct {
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
};

test Wake {
    const wake: Wake = try .init();
    defer wake.deinit();
    var fds = [_]posix.pollfd{.{ .fd = wake.in, .events = posix.POLL.IN }};
    try std.testing.expectEqual(0, try posix.poll(&fds, 0));
    for (0..100) |_| wake.ring();
    try std.testing.expectEqual(1, try posix.poll(&fds, 0));
    wake.clear();
    try std.testing.expectEqual(0, try posix.poll(&fds, 0));
}

test {
    _ = backend;
}
