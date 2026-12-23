//! A Wayland client for a single window, speaking the wire protocol directly.
//!
//! Every message is `object id, size << 16 | opcode, arguments...` in 32-bit
//! words of native byte order. File descriptors travel as ancillary data.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

pub const Event = union(enum) {
    /// The window's size (logical pixels) or scale changed.
    resize,
    /// The compositor is ready for another frame.
    frame,
    close,
    pointer_move: struct { x: f32, y: f32 },
    pointer_leave,
    button: struct { code: u32, pressed: bool },
    /// In logical pixels; positive moves the content up.
    scroll: f32,
    /// `code` is a Linux evdev key code.
    key: struct { code: u32, pressed: bool },
    modifiers: Modifiers,
    /// Keyboard focus was lost, so no release events will follow.
    keyboard_leave,
    repeat_info: struct { rate: u32, delay_ms: u32 },
};

pub const Modifiers = struct { shift: bool = false, ctrl: bool = false, alt: bool = false };

pub const Cursor = enum(u32) { default = 1, pointer = 4, text = 9 };

pub const Buffer = struct {
    id: u32,
    memory: []align(std.heap.page_size_min) u8,
    /// Device pixels.
    width: u32,
    height: u32,
    /// Being read by the compositor.
    busy: bool = false,

    pub fn pixels(b: *Buffer) []u32 {
        return @ptrCast(b.memory);
    }
};

pub const Window = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    out: std.ArrayList(u8) = .empty,
    out_fds: std.ArrayList(posix.fd_t) = .empty,
    in: std.ArrayList(u8) = .empty,
    in_fds: std.ArrayList(posix.fd_t) = .empty,
    events: std.ArrayList(Event) = .empty,

    next_id: u32 = 2,
    free_ids: std.ArrayList(u32) = .empty,
    // Object ids; zero means the object does not exist.
    registry: u32 = 0,
    sync: u32 = 0,
    compositor: u32 = 0,
    compositor_version: u32 = 0,
    shm: u32 = 0,
    wm_base: u32 = 0,
    seat: u32 = 0,
    seat_version: u32 = 0,
    decoration_manager: u32 = 0,
    cursor_manager: u32 = 0,
    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    decoration: u32 = 0,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    cursor_device: u32 = 0,
    frame_callback: u32 = 0,

    buffers: std.ArrayList(*Buffer) = .empty,
    /// Logical pixels.
    width: u32,
    height: u32,
    pending_width: u32 = 0,
    pending_height: u32 = 0,
    scale: u32 = 1,
    configured: bool = false,
    pointer_serial: u32 = 0,
    cursor: ?Cursor = null,
    axis: f32 = 0,
    axis_wheel: f32 = 0,

    const display = 1;

    pub fn open(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map, width: u32, height: u32) !*Window {
        const name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
        var path_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
        const path = if (std.mem.startsWith(u8, name, "/")) name else std.fmt.bufPrint(&path_buf, "{s}/{s}", .{
            environ.get("XDG_RUNTIME_DIR") orelse return error.NoWaylandDisplay, name,
        }) catch return error.NoWaylandDisplay;
        const address = Io.net.UnixAddress.init(path) catch return error.NoWaylandDisplay;
        const stream = address.connect(io) catch return error.NoWaylandDisplay;

        const w = try gpa.create(Window);
        w.* = .{ .gpa = gpa, .io = io, .stream = stream, .width = width, .height = height };
        errdefer w.close();

        w.registry = try w.newId();
        try w.request(display, 1, .{w.registry});
        try w.roundtrip();
        if (w.compositor == 0 or w.shm == 0 or w.wm_base == 0) return error.UnsupportedCompositor;

        w.surface = try w.newId();
        try w.request(w.compositor, 0, .{w.surface});
        w.xdg_surface = try w.newId();
        try w.request(w.wm_base, 2, .{ w.xdg_surface, w.surface });
        w.toplevel = try w.newId();
        try w.request(w.xdg_surface, 1, .{w.toplevel});
        try w.request(w.toplevel, 3, .{@as([]const u8, "browser-zig")}); // set_app_id
        if (w.decoration_manager != 0) {
            w.decoration = try w.newId();
            try w.request(w.decoration_manager, 1, .{ w.decoration, w.toplevel });
            try w.request(w.decoration, 1, .{@as(u32, 2)}); // Ask for server-side.
        }
        try w.request(w.surface, 6, .{}); // The first commit asks for a configure.
        while (!w.configured) try w.wait();
        return w;
    }

    pub fn close(w: *Window) void {
        w.stream.close(w.io); // The compositor cleans up everything we made.
        for (w.buffers.items) |b| {
            posix.munmap(b.memory);
            w.gpa.destroy(b);
        }
        for (w.in_fds.items) |fd| _ = linux.close(fd);
        for (w.out_fds.items) |fd| _ = linux.close(fd);
        w.buffers.deinit(w.gpa);
        w.out.deinit(w.gpa);
        w.out_fds.deinit(w.gpa);
        w.in.deinit(w.gpa);
        w.in_fds.deinit(w.gpa);
        w.events.deinit(w.gpa);
        w.free_ids.deinit(w.gpa);
        w.gpa.destroy(w);
    }

    pub fn handle(w: *const Window) posix.fd_t {
        return w.stream.socket.handle;
    }

    pub fn setTitle(w: *Window, title: []const u8) !void {
        // Messages are limited to 4 KiB. Cut on a character boundary.
        var len: usize = @min(title.len, 256);
        while (len > 0 and len < title.len and title[len] & 0xC0 == 0x80) len -= 1;
        if (std.mem.findScalar(u8, title[0..len], 0)) |nul| len = nul;
        const text = if (std.unicode.utf8ValidateSlice(title[0..len])) title[0..len] else "Browser";
        try w.request(w.toplevel, 2, .{text});
    }

    pub fn setCursor(w: *Window, cursor: Cursor) !void {
        if (w.cursor == cursor or w.cursor_device == 0) return;
        w.cursor = cursor;
        try w.request(w.cursor_device, 1, .{ w.pointer_serial, @as(u32, @backingInt(cursor)) });
    }

    // --- Frames ---

    /// A buffer to draw the next frame into, or null while the compositor is
    /// still busy with earlier ones. Finish with `present`.
    pub fn acquire(w: *Window) !?*Buffer {
        if (w.frame_callback != 0) return null;
        const width = w.width * w.scale;
        const height = w.height * w.scale;
        var i: usize = 0;
        while (i < w.buffers.items.len) {
            const b = w.buffers.items[i];
            if (b.busy) {
                i += 1;
            } else if (b.width == width and b.height == height) {
                return b;
            } else { // Left over from another window size.
                try w.request(b.id, 0, .{});
                posix.munmap(b.memory);
                w.gpa.destroy(b);
                _ = w.buffers.swapRemove(i);
            }
        }
        if (w.buffers.items.len >= 4) return null;
        const b = try w.createBuffer(width, height);
        errdefer w.gpa.destroy(b);
        try w.buffers.append(w.gpa, b);
        return b;
    }

    fn createBuffer(w: *Window, width: u32, height: u32) !*Buffer {
        const stride = width * 4;
        const size: usize = @as(usize, stride) * height;
        if (size > std.math.maxInt(i32)) return error.WindowTooLarge;
        const fd = try posix.memfd_create("browser-frame", linux.MFD.CLOEXEC);
        {
            errdefer _ = linux.close(fd);
            if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.OutOfMemory;
        }
        const memory = posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0) catch |err| {
            _ = linux.close(fd);
            return err;
        };
        errdefer posix.munmap(memory);
        try w.out_fds.append(w.gpa, fd); // Closed once sent.

        const pool = try w.newId();
        try w.request(w.shm, 0, .{ pool, @as(u32, @intCast(size)) });
        const b = try w.gpa.create(Buffer);
        errdefer w.gpa.destroy(b);
        b.* = .{ .id = try w.newId(), .memory = memory, .width = width, .height = height };
        try w.request(pool, 0, .{ b.id, @as(u32, 0), width, height, stride, @as(u32, 1) }); // XRGB8888
        try w.request(pool, 1, .{});
        return b;
    }

    pub fn present(w: *Window, b: *Buffer) !void {
        b.busy = true;
        if (w.compositor_version >= 3) try w.request(w.surface, 8, .{w.scale});
        try w.request(w.surface, 1, .{ b.id, @as(u32, 0), @as(u32, 0) });
        try w.request(w.surface, 2, .{ @as(u32, 0), @as(u32, 0), w.width, w.height });
        w.frame_callback = try w.newId();
        try w.request(w.surface, 3, .{w.frame_callback});
        try w.request(w.surface, 6, .{});
    }

    // --- Wire protocol: sending ---

    fn newId(w: *Window) !u32 {
        if (w.free_ids.pop()) |id| return id;
        defer w.next_id += 1;
        return w.next_id;
    }

    fn request(w: *Window, object: u32, opcode: u16, args: anytype) !void {
        const start = w.out.items.len;
        errdefer w.out.shrinkRetainingCapacity(start);
        try w.word(object);
        try w.word(0); // Patched below.
        inline for (args) |arg| switch (@TypeOf(arg)) {
            u32 => try w.word(arg),
            []const u8 => {
                try w.word(@intCast(arg.len + 1));
                try w.out.appendSlice(w.gpa, arg);
                try w.out.appendNTimes(w.gpa, 0, 4 - arg.len % 4);
            },
            else => |T| @compileError("unsupported argument type " ++ @typeName(T)),
        };
        const size: u32 = @intCast(w.out.items.len - start);
        std.debug.assert(size <= 4096);
        std.mem.writeInt(u32, w.out.items[start + 4 ..][0..4], size << 16 | opcode, .native);
    }

    fn word(w: *Window, value: u32) !void {
        try w.out.appendSlice(w.gpa, std.mem.asBytes(&value));
    }

    pub fn flush(w: *Window) !void {
        var sent: usize = 0;
        while (sent < w.out.items.len) {
            const fds = w.out_fds.items[0..@min(w.out_fds.items.len, max_fds)];
            var control: [Io.net.cmsg.space(max_fds * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            const header: *linux.cmsghdr = @ptrCast(&control);
            header.* = .{ .len = Io.net.cmsg.len(fds.len * 4), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * 4], std.mem.sliceAsBytes(fds));
            const rest = w.out.items[sent..];
            const iov: [1]posix.iovec_const = .{.{ .base = rest.ptr, .len = rest.len }};
            const message: linux.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = if (fds.len > 0) &control else null,
                .controllen = if (fds.len > 0) Io.net.cmsg.space(fds.len * 4) else 0,
                .flags = 0,
            };
            const rc = linux.sendmsg(w.handle(), &message, linux.MSG.NOSIGNAL);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    sent += rc;
                    for (fds) |fd| _ = linux.close(fd);
                    w.out_fds.replaceRangeAssumeCapacity(0, fds.len, &.{});
                },
                .INTR => {},
                .AGAIN => {
                    var poll = [_]posix.pollfd{.{ .fd = w.handle(), .events = posix.POLL.OUT }};
                    _ = try posix.poll(&poll, -1);
                },
                else => return error.WaylandDisconnected,
            }
        }
        w.out.clearRetainingCapacity();
    }

    // --- Wire protocol: receiving ---

    const max_fds = 28;

    fn roundtrip(w: *Window) !void {
        w.sync = try w.newId();
        try w.request(display, 0, .{w.sync});
        while (w.sync != 0) try w.wait();
    }

    /// Blocks until at least one batch of messages has been handled.
    fn wait(w: *Window) !void {
        try w.flush();
        var poll = [_]posix.pollfd{.{ .fd = w.handle(), .events = posix.POLL.IN }};
        _ = try posix.poll(&poll, -1);
        try w.receive();
    }

    /// Reads what is available and appends to `events`. Call when readable.
    pub fn receive(w: *Window) !void {
        try w.in.ensureUnusedCapacity(w.gpa, 16 * 1024);
        const space = w.in.unusedCapacitySlice();
        var control: [Io.net.cmsg.space(max_fds * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov: [1]posix.iovec = .{.{ .base = space.ptr, .len = space.len }};
        var message: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const rc = linux.recvmsg(w.handle(), &message, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return,
            else => return error.WaylandDisconnected,
        }
        if (rc == 0) return error.WaylandDisconnected;
        w.in.items.len += rc;
        var it: Io.net.cmsg.Iterator = .{ .control = @alignCast(control[0..message.controllen]) };
        while (it.next()) |m| {
            if (m.header.level != linux.SOL.SOCKET or m.header.type != linux.SCM.RIGHTS) continue;
            for (0..m.data.len / 4) |i| {
                try w.in_fds.append(w.gpa, std.mem.readInt(i32, m.data[i * 4 ..][0..4], .native));
            }
        }

        var pos: usize = 0;
        while (w.in.items.len - pos >= 8) {
            const head = w.in.items[pos..][0..8];
            const object = std.mem.readInt(u32, head[0..4], .native);
            const second = std.mem.readInt(u32, head[4..8], .native);
            const size = second >> 16;
            if (size < 8) return error.WaylandProtocol;
            if (w.in.items.len - pos < size) break;
            var args: Args = .{ .bytes = w.in.items[pos + 8 .. pos + size] };
            try w.dispatch(object, @truncate(second), &args);
            pos += size;
        }
        w.in.replaceRangeAssumeCapacity(0, pos, &.{});
    }

    const Args = struct {
        bytes: []const u8,

        fn uint(a: *Args) !u32 {
            if (a.bytes.len < 4) return error.WaylandProtocol;
            defer a.bytes = a.bytes[4..];
            return std.mem.readInt(u32, a.bytes[0..4], .native);
        }
        fn int(a: *Args) !i32 {
            return @bitCast(try a.uint());
        }
        /// 24.8 fixed point.
        fn fixed(a: *Args) !f32 {
            return @as(f32, @floatFromInt(try a.int())) / 256;
        }
        fn string(a: *Args) ![]const u8 {
            const len = try a.uint();
            const padded = std.mem.alignForward(usize, len, 4);
            if (len == 0 or padded > a.bytes.len) return error.WaylandProtocol;
            defer a.bytes = a.bytes[padded..];
            return a.bytes[0 .. len - 1];
        }
    };

    fn emit(w: *Window, event: Event) !void {
        try w.events.append(w.gpa, event);
    }

    fn dispatch(w: *Window, object: u32, opcode: u16, args: *Args) !void {
        if (object == 0) return error.WaylandProtocol;
        if (object == display) switch (opcode) {
            0 => {
                const id = try args.uint();
                const code = try args.uint();
                std.log.err("wayland: object {d}, code {d}: {s}", .{ id, code, try args.string() });
                return error.WaylandProtocol;
            },
            1 => try w.free_ids.append(w.gpa, try args.uint()),
            else => {},
        } else if (object == w.registry) {
            if (opcode == 0) try w.global(args);
        } else if (object == w.sync) {
            w.sync = 0;
        } else if (object == w.frame_callback) {
            w.frame_callback = 0;
            try w.emit(.frame);
        } else if (object == w.wm_base) {
            try w.request(w.wm_base, 3, .{try args.uint()}); // Answer a ping.
        } else if (object == w.toplevel) switch (opcode) {
            0 => {
                w.pending_width = try args.uint();
                w.pending_height = try args.uint();
            },
            1 => try w.emit(.close),
            else => {},
        } else if (object == w.xdg_surface) {
            try w.request(w.xdg_surface, 4, .{try args.uint()});
            const width = if (w.pending_width == 0) w.width else w.pending_width;
            const height = if (w.pending_height == 0) w.height else w.pending_height;
            if (!w.configured or width != w.width or height != w.height) {
                w.width = width;
                w.height = height;
                w.configured = true;
                try w.emit(.resize);
            }
        } else if (object == w.surface) {
            if (opcode == 2) { // preferred_buffer_scale
                const scale = std.math.clamp(try args.uint(), 1, 8);
                if (scale != w.scale) {
                    w.scale = scale;
                    try w.emit(.resize);
                }
            }
        } else if (object == w.seat) {
            if (opcode == 0) try w.seatCapabilities(try args.uint());
        } else if (object == w.pointer) {
            try w.pointerEvent(opcode, args);
        } else if (object == w.keyboard) {
            try w.keyboardEvent(opcode, args);
        } else for (w.buffers.items) |b| {
            if (b.id == object) b.busy = false;
        }
    }

    fn global(w: *Window, args: *Args) !void {
        const name = try args.uint();
        const interface = try args.string();
        const version = try args.uint();
        const Known = struct { []const u8, *u32, u32 };
        for ([_]Known{
            .{ "wl_compositor", &w.compositor, 6 },
            .{ "wl_shm", &w.shm, 1 },
            .{ "xdg_wm_base", &w.wm_base, 1 },
            .{ "wl_seat", &w.seat, 8 },
            .{ "zxdg_decoration_manager_v1", &w.decoration_manager, 1 },
            .{ "wp_cursor_shape_manager_v1", &w.cursor_manager, 1 },
        }) |known| {
            const wanted, const id, const max_version = known;
            if (!std.mem.eql(u8, interface, wanted) or id.* != 0) continue;
            const bound = @min(version, max_version);
            if (id == &w.compositor) w.compositor_version = bound;
            if (id == &w.seat) w.seat_version = bound;
            id.* = try w.newId();
            try w.request(w.registry, 0, .{ name, wanted, bound, id.* });
        }
    }

    fn seatCapabilities(w: *Window, capabilities: u32) !void {
        if (capabilities & 1 != 0 and w.pointer == 0) {
            w.pointer = try w.newId();
            try w.request(w.seat, 0, .{w.pointer});
            if (w.cursor_manager != 0) {
                w.cursor_device = try w.newId();
                try w.request(w.cursor_manager, 1, .{ w.cursor_device, w.pointer });
            }
        }
        // When a device goes away its object goes stale, and a new one is needed once
        // the capability returns.
        if (capabilities & 1 == 0 and w.pointer != 0) {
            if (w.cursor_device != 0) try w.request(w.cursor_device, 0, .{});
            if (w.seat_version >= 3) try w.request(w.pointer, 1, .{});
            w.cursor_device = 0;
            w.pointer = 0;
            try w.emit(.pointer_leave);
        }
        if (capabilities & 2 == 0 and w.keyboard != 0) {
            if (w.seat_version >= 3) try w.request(w.keyboard, 0, .{});
            w.keyboard = 0;
            try w.emit(.keyboard_leave);
        }
        if (capabilities & 2 != 0 and w.keyboard == 0) {
            w.keyboard = try w.newId();
            try w.request(w.seat, 1, .{w.keyboard});
        }
    }

    fn pointerEvent(w: *Window, opcode: u16, args: *Args) !void {
        switch (opcode) {
            0 => { // enter: serial, surface, x, y
                w.pointer_serial = try args.uint();
                _ = try args.uint();
                w.cursor = null; // Undefined until set after each enter.
                try w.setCursor(.default);
                try w.emit(.{ .pointer_move = .{ .x = try args.fixed(), .y = try args.fixed() } });
            },
            1 => try w.emit(.pointer_leave),
            2 => { // motion: time, x, y
                _ = try args.uint();
                try w.emit(.{ .pointer_move = .{ .x = try args.fixed(), .y = try args.fixed() } });
            },
            3 => { // button: serial, time, button, state
                _ = try args.uint();
                _ = try args.uint();
                const code = try args.uint();
                try w.emit(.{ .button = .{ .code = code, .pressed = try args.uint() == 1 } });
            },
            4 => { // axis: time, axis, value
                _ = try args.uint();
                const vertical = try args.uint() == 0;
                const value = try args.fixed();
                if (vertical) w.axis += value;
                if (w.seat_version < 5) try w.scrollFrame();
            },
            5 => try w.scrollFrame(),
            9 => { // axis_value120: axis, value
                const vertical = try args.uint() == 0;
                const value = try args.int();
                if (vertical) w.axis_wheel += @as(f32, @floatFromInt(value)) / 120;
            },
            else => {},
        }
    }

    /// Combines the scroll events of one pointer frame. Wheels report both whole
    /// clicks and a distance; only the clicks count then.
    fn scrollFrame(w: *Window) !void {
        const pixels_per_click = 90;
        const distance = if (w.axis_wheel != 0) w.axis_wheel * pixels_per_click else w.axis * 1.5;
        w.axis = 0;
        w.axis_wheel = 0;
        if (distance != 0) try w.emit(.{ .scroll = distance });
    }

    fn keyboardEvent(w: *Window, opcode: u16, args: *Args) !void {
        switch (opcode) {
            0 => { // keymap: format, fd, size. Unused, but the descriptor is ours to close.
                if (w.in_fds.items.len > 0) _ = linux.close(w.in_fds.orderedRemove(0));
            },
            2 => try w.emit(.keyboard_leave),
            3 => { // key: serial, time, key, state
                _ = try args.uint();
                _ = try args.uint();
                const code = try args.uint();
                const state = try args.uint();
                if (state <= 1) try w.emit(.{ .key = .{ .code = code, .pressed = state == 1 } });
            },
            4 => { // modifiers: serial, depressed, latched, locked, group
                _ = try args.uint();
                const active = try args.uint() | try args.uint();
                // Bit positions every xkb keymap in practice agrees on.
                try w.emit(.{ .modifiers = .{ .shift = active & 1 != 0, .ctrl = active & 4 != 0, .alt = active & 8 != 0 } });
            },
            5 => {
                const rate = try args.int();
                const delay = try args.int();
                try w.emit(.{ .repeat_info = .{ .rate = @intCast(@max(0, rate)), .delay_ms = @intCast(@max(0, delay)) } });
            },
            else => {},
        }
    }
};
