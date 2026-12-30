//! What Windows does differently: the window, signals and memory.

const std = @import("std");
const windows = std.os.windows;
const Canvas = @import("Canvas.zig");
const keys = @import("keys.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Event = platform.Event;
const Cursor = platform.Cursor;
const Handle = windows.HANDLE;

pub const Buffer = struct {
    memory: []u32,
    bitmap: Handle,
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

/// The window procedure finds the window here.
var the_window: ?*Window = null;

pub const Window = struct {
    gpa: Allocator,
    events: std.ArrayList(Event) = .empty,
    width: u32,
    height: u32,
    scale: u32 = 1,

    handle: Handle,
    /// Draws from the bitmap of the buffer.
    source: Handle,
    /// Windows copies the pixels when they are shown, so that one is enough.
    buffer: ?Buffer = null,
    /// Tells when it is time for another frame.
    timer: Handle,
    is_frame_pending: bool = false,
    redraw: ?platform.Redraw = null,
    /// What went wrong while Windows was calling us.
    failure: ?anyerror = null,
    cursor: Cursor = .default,
    is_pointer_inside: bool = false,
    buttons: u32 = 0,
    modifiers: platform.Modifiers = .{},
    clipboard: std.ArrayList(u8) = .empty,

    pub fn open(gpa: Allocator, _: Io, _: *const std.process.Environ.Map, width: u32, height: u32) !*Window {
        std.debug.assert(the_window == null);
        const per_monitor_aware_v2: isize = -4;
        _ = SetProcessDpiAwarenessContext(per_monitor_aware_v2);
        const instance = GetModuleHandleW(null);
        const class_name = std.unicode.utf8ToUtf16LeStringLiteral("browser-zig");
        const class: WindowClass = .{ .procedure = windowProcedure, .instance = instance, .cursor = LoadCursorW(null, arrow_cursor), .name = class_name };
        if (RegisterClassExW(&class) == 0) return error.NoDisplay;
        errdefer _ = UnregisterClassW(class_name, instance);
        const handle = CreateWindowExW(0, class_name, std.unicode.utf8ToUtf16LeStringLiteral("Browser"), window_style, use_default, use_default, @intCast(width), @intCast(height), null, null, instance, null) orelse return error.NoDisplay;
        errdefer _ = DestroyWindow(handle);
        const source = CreateCompatibleDC(null) orelse return error.SystemResources;
        errdefer _ = DeleteDC(source);
        const timer = CreateWaitableTimerExW(null, null, high_resolution, all_access) orelse
            CreateWaitableTimerExW(null, null, 0, all_access) orelse return error.SystemResources;
        errdefer _ = CloseHandle(timer);

        const w = try gpa.create(Window);
        w.* = .{ .gpa = gpa, .width = width, .height = height, .handle = handle, .source = source, .timer = timer };
        the_window = w;
        const dpi = GetDpiForWindow(handle);
        const scale = scaleOf(dpi);
        var frame: Rect = .{ .left = 0, .top = 0, .right = @intCast(width * scale), .bottom = @intCast(height * scale) };
        _ = AdjustWindowRectExForDpi(&frame, window_style, 0, 0, dpi);
        _ = SetWindowPos(handle, null, 0, 0, frame.right - frame.left, frame.bottom - frame.top, no_move | no_z_order | no_activate);
        _ = ShowWindow(handle, show_normal);
        w.measure();

        var delay: u32 = 1;
        var speed: u32 = 31;
        _ = SystemParametersInfoW(get_keyboard_delay, 0, &delay, 0);
        _ = SystemParametersInfoW(get_keyboard_speed, 0, &speed, 0);
        // The delay goes from 0 for 250 ms to 3 for a second, and the speed from 0 for 2.5 to 31 for 30 a second.
        w.emit(.{ .repeat_info = .{ .rate = 3 + @as(u32, @min(speed, 31)) * 27 / 31, .delay_ms = (@as(u32, @min(delay, 3)) + 1) * 250 } });
        return w;
    }

    pub fn close(w: *Window) void {
        the_window = null;
        _ = DestroyWindow(w.handle);
        _ = DeleteDC(w.source);
        w.dropBuffer();
        _ = CloseHandle(w.timer);
        w.events.deinit(w.gpa);
        w.clipboard.deinit(w.gpa);
        w.gpa.destroy(w);
    }

    pub fn setTitle(w: *Window, title: []const u8) !void {
        const text = std.unicode.utf8ToUtf16LeAllocZ(w.gpa, title) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidUtf8 => return,
        };
        defer w.gpa.free(text);
        _ = SetWindowTextW(w.handle, text);
    }

    pub fn setCursor(w: *Window, cursor: Cursor) !void {
        if (w.cursor == cursor) return;
        w.cursor = cursor;
        if (w.is_pointer_inside) w.showCursor();
    }

    fn showCursor(w: *Window) void {
        _ = SetCursor(LoadCursorW(null, switch (w.cursor) {
            .default => arrow_cursor,
            .pointer => hand_cursor,
            .text => text_cursor,
        }));
    }

    pub fn copy(w: *Window, text: []const u8) !void {
        const wide = toClipboard(w.gpa, text) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidUtf8 => return,
        };
        defer w.gpa.free(wide);
        const bytes = std.mem.sliceAsBytes(wide[0 .. wide.len + 1]);
        const memory = GlobalAlloc(moveable, bytes.len) orelse return error.OutOfMemory;
        // The clipboard owns the memory only once it has it.
        var is_ours = true;
        defer if (is_ours) {
            _ = GlobalFree(memory);
        };
        @memcpy(GlobalLock(memory) orelse return, bytes);
        _ = GlobalUnlock(memory);
        if (OpenClipboard(w.handle) == 0) return;
        defer _ = CloseClipboard();
        _ = EmptyClipboard();
        if (SetClipboardData(unicode_text, memory) != null) is_ours = false;
    }

    /// The text stays valid until the next call.
    pub fn paste(w: *Window) ![]const u8 {
        w.clipboard.clearRetainingCapacity();
        if (OpenClipboard(w.handle) == 0) return "";
        defer _ = CloseClipboard();
        const memory = GetClipboardData(unicode_text) orelse return "";
        const bytes = GlobalLock(memory) orelse return "";
        defer _ = GlobalUnlock(memory);
        const wide: []const u16 = @as([*]const u16, @ptrCast(@alignCast(bytes)))[0 .. GlobalSize(memory) / 2];
        try fromClipboard(w.gpa, wide[0 .. std.mem.findScalar(u16, wide, 0) orelse wide.len], &w.clipboard);
        return w.clipboard.items;
    }

    /// Returns null when it is too early for another frame. An event tells when to try again.
    pub fn acquire(w: *Window) !?*Buffer {
        if (w.is_frame_pending) return null;
        const width = w.width * w.scale;
        const height = w.height * w.scale;
        if (w.buffer) |*b| {
            if (b.width == width and b.height == height) {
                _ = GdiFlush();
                return b;
            }
        }
        const info: BitmapInfo = .{ .width = @intCast(width), .height = -@as(i32, @intCast(height)) };
        var bits: ?*anyopaque = null;
        const bitmap = CreateDIBSection(null, &info, 0, &bits, null, 0) orelse return error.OutOfMemory;
        _ = SelectObject(w.source, bitmap);
        w.dropBuffer();
        w.buffer = .{ .memory = @as([*]u32, @ptrCast(@alignCast(bits.?)))[0 .. @as(usize, width) * height], .bitmap = bitmap, .width = width, .height = height };
        return &w.buffer.?;
    }

    /// Something else has to be selected by then.
    fn dropBuffer(w: *Window) void {
        if (w.buffer) |b| _ = DeleteObject(b.bitmap);
        w.buffer = null;
    }

    /// Gives back a buffer without showing it.
    pub fn discard(_: *Window, _: *Buffer) void {}

    pub fn present(w: *Window, _: *Buffer, area: Canvas.Rect) !void {
        if (GetDC(w.handle)) |target| {
            defer _ = ReleaseDC(w.handle, target);
            w.show(target, .{ .left = @intCast(area.left), .top = @intCast(area.top), .right = @intCast(area.right), .bottom = @intCast(area.bottom) });
        }
        const hundred_ns_per_frame = 10_000_000 / 60;
        // Negative times count from now.
        if (SetWaitableTimer(w.timer, &@as(i64, -hundred_ns_per_frame), 0, null, null, 0) != 0) w.is_frame_pending = true;
    }

    fn show(w: *Window, target: Handle, area: Rect) void {
        if (w.buffer == null) return;
        _ = BitBlt(target, area.left, area.top, area.right - area.left, area.bottom - area.top, w.source, area.left, area.top, source_copy);
    }

    pub fn flush(_: *Window) !void {}

    /// Waits for events, the signal or the end of the time, and adds what has happened to `events`.
    pub fn waitForEvents(w: *Window, wake: platform.Wake, timeout_ms: i32, redraw: platform.Redraw) !void {
        w.redraw = redraw;
        defer w.redraw = null;
        const handles = [_]Handle{ wake.event, w.timer };
        const timeout: u32 = if (w.events.items.len > 0) 0 else @intCast(timeout_ms);
        const signal = MsgWaitForMultipleObjectsEx(handles.len, &handles, timeout, all_input, input_available);
        if (signal == 1) w.frameDue();
        var message: Message = undefined;
        while (PeekMessageW(&message, null, 0, 0, remove) != 0) _ = DispatchMessageW(&message);
        if (signal == 0) wake.clear();
        if (w.failure) |err| return err;
    }

    fn frameDue(w: *Window) void {
        w.is_frame_pending = false;
        w.emit(.frame);
    }

    fn emit(w: *Window, event: Event) void {
        w.events.append(w.gpa, event) catch |err| {
            w.failure = err;
        };
    }

    fn drawNow(w: *Window) void {
        const redraw = w.redraw orelse return;
        if (w.failure != null) return;
        redraw.call(redraw.context) catch |err| {
            w.failure = err;
        };
    }

    /// Looks at the size of the window and the density of its screen.
    fn measure(w: *Window) void {
        var client: Rect = undefined;
        if (IsIconic(w.handle) != 0 or GetClientRect(w.handle, &client) == 0) return;
        const scale = scaleOf(GetDpiForWindow(w.handle));
        const width = std.math.divCeil(u32, @intCast(@max(1, client.right)), scale) catch unreachable;
        const height = std.math.divCeil(u32, @intCast(@max(1, client.bottom)), scale) catch unreachable;
        if (width == w.width and height == w.height and scale == w.scale) return;
        w.width = width;
        w.height = height;
        w.scale = scale;
        w.emit(.resize);
        // The new size should show together with the new frame of the window.
        w.is_frame_pending = false;
        w.drawNow();
    }

    fn pointerMoved(w: *Window, position: isize) void {
        if (!w.is_pointer_inside) {
            w.is_pointer_inside = true;
            var track: TrackMouse = .{ .window = w.handle };
            _ = TrackMouseEvent(&track);
        }
        const scale: f32 = @floatFromInt(w.scale);
        const x: f32 = @floatFromInt(signedWord(position, 0));
        const y: f32 = @floatFromInt(signedWord(position, 16));
        w.emit(.{ .pointer_move = .{ .x = x / scale, .y = y / scale } });
    }

    fn button(w: *Window, code: u32, pressed: bool, position: isize) void {
        w.pointerMoved(position);
        const bit = @as(u32, 1) << @intCast(code - keys.button_left);
        // Drags go on outside of the window.
        if (pressed) {
            if (w.buttons == 0) _ = SetCapture(w.handle);
            w.buttons |= bit;
        } else {
            w.buttons &= ~bit;
            if (w.buttons == 0) _ = ReleaseCapture();
        }
        w.emit(.{ .button = .{ .code = code, .pressed = pressed } });
    }

    fn key(w: *Window, virtual: usize, details: isize) void {
        const bits: u32 = @truncate(@as(usize, @bitCast(details)));
        const pressed = bits >> 31 == 0;
        const was_pressed = bits >> 30 & 1 != 0;
        // The browser repeats keys itself.
        if (!pressed or !was_pressed) {
            var scan_code = bits >> 16 & 0xFF;
            var is_extended = bits >> 24 & 1 != 0;
            // Programs that press keys may leave it out.
            if (scan_code == 0) {
                const found = MapVirtualKeyW(@truncate(virtual), virtual_to_scan_code);
                scan_code = found & 0xFF;
                is_extended = found >> 8 == 0xE0;
            }
            if (linuxKey(scan_code, is_extended)) |code| w.emit(.{ .key = .{ .code = code, .pressed = pressed } });
        }
        w.setModifiers(.{ .shift = isDown(0x10), .ctrl = isDown(0x11), .alt = isDown(0x12) });
    }

    fn setModifiers(w: *Window, modifiers: platform.Modifiers) void {
        if (std.meta.eql(w.modifiers, modifiers)) return;
        w.modifiers = modifiers;
        w.emit(.{ .modifiers = modifiers });
    }
};

fn windowProcedure(handle: Handle, message: u32, wide: usize, long: isize) callconv(.winapi) isize {
    // Other windows of this thread, and this one while it opens and closes
    const w = the_window orelse return DefWindowProcW(handle, message, wide, long);
    switch (message) {
        WM.close => w.emit(.close),
        WM.size => w.measure(),
        WM.dpi_changed => {
            const wanted: *const Rect = @ptrFromInt(@as(usize, @bitCast(long)));
            _ = SetWindowPos(handle, null, wanted.left, wanted.top, wanted.right - wanted.left, wanted.bottom - wanted.top, no_z_order | no_activate);
            w.measure();
        },
        WM.erase_background => return 1,
        WM.paint => {
            var paint: Paint = undefined;
            if (BeginPaint(handle, &paint)) |target| w.show(target, paint.area);
            _ = EndPaint(handle, &paint);
        },
        // Windows keeps control while the user moves or resizes the window, but still sends messages.
        WM.enter_size_move => _ = SetTimer(handle, 1, 15, null),
        WM.exit_size_move => _ = KillTimer(handle, 1),
        WM.timer => {
            if (WaitForSingleObject(w.timer, 0) == 0) w.frameDue();
            w.drawNow();
        },
        WM.set_cursor => {
            const client_area = 1;
            if (long & 0xFFFF != client_area) return DefWindowProcW(handle, message, wide, long);
            w.showCursor();
            return 1;
        },
        WM.mouse_move => w.pointerMoved(long),
        WM.mouse_leave => {
            w.is_pointer_inside = false;
            w.emit(.pointer_leave);
        },
        WM.left_down => w.button(keys.button_left, true, long),
        WM.left_up => w.button(keys.button_left, false, long),
        WM.right_down => w.button(keys.button_right, true, long),
        WM.right_up => w.button(keys.button_right, false, long),
        WM.middle_down => w.button(keys.button_middle, true, long),
        WM.middle_up => w.button(keys.button_middle, false, long),
        WM.x_down, WM.x_up => {
            const x_button: u32 = if (wide >> 16 & 0xFFFF == 2) keys.button_forward else keys.button_back;
            w.button(x_button, message == WM.x_down, long);
            return 1;
        },
        WM.capture_changed => w.buttons = 0,
        WM.mouse_wheel => {
            const clicks = @as(f32, @floatFromInt(signedWord(@bitCast(wide), 16))) / 120;
            w.emit(.{ .scroll = -clicks * platform.pixels_per_click });
        },
        WM.key_down, WM.key_up, WM.system_key_down, WM.system_key_up => {
            w.key(wide, long);
            const f4 = 0x73;
            // Closes the window. The other keys with Alt would only open menus.
            if (message == WM.system_key_down and wide == f4) return DefWindowProcW(handle, message, wide, long);
        },
        WM.kill_focus => {
            w.emit(.keyboard_leave);
            w.setModifiers(.{});
        },
        else => return DefWindowProcW(handle, message, wide, long),
    }
    return 0;
}

fn scaleOf(dpi: u32) u32 {
    return std.math.clamp((dpi + 48) / 96, 1, 8);
}

fn signedWord(value: isize, comptime shift: u6) i16 {
    return @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value)) >> shift)));
}

fn isDown(virtual: c_int) bool {
    return GetKeyState(virtual) < 0;
}

/// Linux took over the codes of old keyboards, and only numbers the keys that came later differently.
fn linuxKey(scan_code: u32, is_extended: bool) ?u32 {
    if (!is_extended) return if (scan_code >= 1 and scan_code <= 88) scan_code else null;
    return switch (scan_code) {
        0x1C => keys.keypad_enter,
        0x1D => 97,
        0x35 => 98,
        0x38 => 100,
        0x47 => keys.home,
        0x48 => keys.up,
        0x49 => keys.page_up,
        0x4B => keys.left,
        0x4D => keys.right,
        0x4F => keys.end,
        0x50 => keys.down,
        0x51 => keys.page_down,
        0x52 => 110,
        0x53 => keys.delete,
        else => null,
    };
}

test linuxKey {
    try std.testing.expectEqual('a', keys.character(linuxKey(0x1E, false).?, false));
    try std.testing.expectEqual(keys.f5, linuxKey(0x3F, false));
    try std.testing.expectEqual(keys.left, linuxKey(0x4B, true));
    try std.testing.expectEqual(null, linuxKey(0x5B, true));
}

/// Windows ends lines with two characters.
fn toClipboard(gpa: Allocator, text: []const u8) error{ OutOfMemory, InvalidUtf8 }![:0]u16 {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (text, 0..) |c, i| {
        if (c == '\n' and (i == 0 or text[i - 1] != '\r')) try lines.append(gpa, '\r');
        try lines.append(gpa, c);
    }
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, lines.items);
}

fn fromClipboard(gpa: Allocator, wide: []const u16, out: *std.ArrayList(u8)) Allocator.Error!void {
    const text = std.unicode.utf16LeToUtf8Alloc(gpa, wide) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return,
    };
    defer gpa.free(text);
    try out.ensureUnusedCapacity(gpa, text.len);
    const removed = std.mem.replace(u8, text, "\r\n", "\n", out.unusedCapacitySlice());
    out.items.len += text.len - removed;
}

test toClipboard {
    const gpa = std.testing.allocator;
    const wide = try toClipboard(gpa, "p\u{e4}ss\nw\u{f6}rd\r\n\u{1F600}");
    defer gpa.free(wide);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("p\u{e4}ss\r\nw\u{f6}rd\r\n\u{1F600}"), wide);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try fromClipboard(gpa, wide, &text);
    try std.testing.expectEqualStrings("p\u{e4}ss\nw\u{f6}rd\n\u{1F600}", text.items);
}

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

/// Windows cannot align reserved memory, so that it takes trying.
pub fn allocAligned(size: usize) Allocator.Error!Region {
    for (0..100) |_| {
        const wide = try reserve(2 * size);
        const start = std.mem.alignForward(usize, @intFromPtr(wide.ptr), size);
        release(wide);
        // Another thread may have taken the addresses meanwhile.
        const memory = VirtualAlloc(@ptrFromInt(start), size, mem_reserve | mem_commit, page_readwrite) orelse continue;
        return @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(memory)))[0..size];
    }
    return error.OutOfMemory;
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

const WM = struct {
    const size = 0x05;
    const kill_focus = 0x08;
    const paint = 0x0F;
    const close = 0x10;
    const erase_background = 0x14;
    const set_cursor = 0x20;
    const key_down = 0x100;
    const key_up = 0x101;
    const system_key_down = 0x104;
    const system_key_up = 0x105;
    const timer = 0x113;
    const mouse_move = 0x200;
    const left_down = 0x201;
    const left_up = 0x202;
    const right_down = 0x204;
    const right_up = 0x205;
    const middle_down = 0x207;
    const middle_up = 0x208;
    const mouse_wheel = 0x20A;
    const x_down = 0x20B;
    const x_up = 0x20C;
    const capture_changed = 0x215;
    const enter_size_move = 0x231;
    const exit_size_move = 0x232;
    const mouse_leave = 0x2A3;
    const dpi_changed = 0x2E0;
};

const window_style = 0x00CF0000;
const use_default: c_int = std.math.minInt(c_int);
const show_normal = 1;
const no_move = 0x02;
const no_z_order = 0x04;
const no_activate = 0x10;
const arrow_cursor = 32512;
const text_cursor = 32513;
const hand_cursor = 32649;
const high_resolution = 0x02;
const all_access = 0x1F0003;
const all_input = 0x4FF;
const input_available = 0x04;
const remove = 1;
const source_copy = 0x00CC0020;
const moveable = 0x02;
const unicode_text = 13;
const get_keyboard_speed = 0x0A;
const get_keyboard_delay = 0x16;
const virtual_to_scan_code = 4;

const Procedure = fn (Handle, u32, usize, isize) callconv(.winapi) isize;
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const Message = extern struct { window: ?Handle, message: u32, wide: usize, long: isize, time: u32, x: i32, y: i32 };
const Paint = extern struct { target: ?Handle, erase: c_int, area: Rect, restore: c_int, update: c_int, reserved: [32]u8 };
const TrackMouse = extern struct { size: u32 = @sizeOf(TrackMouse), flags: u32 = 2, window: Handle, hover_time: u32 = 0 };
const WindowClass = extern struct {
    size: u32 = @sizeOf(WindowClass),
    style: u32 = 0,
    procedure: *const Procedure,
    class_extra: c_int = 0,
    window_extra: c_int = 0,
    instance: ?Handle,
    icon: ?Handle = null,
    cursor: ?Handle,
    background: ?Handle = null,
    menu: ?[*:0]const u16 = null,
    name: [*:0]const u16,
    small_icon: ?Handle = null,
};
/// Rows go from the top down when the height is negative.
const BitmapInfo = extern struct {
    size: u32 = 40,
    width: i32,
    height: i32,
    planes: u16 = 1,
    bits: u16 = 32,
    compression: u32 = 0,
    image_size: u32 = 0,
    x_density: i32 = 0,
    y_density: i32 = 0,
    colors_used: u32 = 0,
    colors_important: u32 = 0,
    colors: [1]u32 = .{0},
};

extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn CreateWaitableTimerExW(attributes: ?*anyopaque, name: ?[*:0]const u16, flags: u32, access: u32) callconv(.winapi) ?Handle;
extern "kernel32" fn SetWaitableTimer(timer: Handle, due: *const i64, period: i32, routine: ?*anyopaque, context: ?*anyopaque, wakes_computer: c_int) callconv(.winapi) c_int;
extern "kernel32" fn GlobalAlloc(flags: u32, size: usize) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalFree(memory: Handle) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalLock(memory: Handle) callconv(.winapi) ?[*]u8;
extern "kernel32" fn GlobalUnlock(memory: Handle) callconv(.winapi) c_int;
extern "kernel32" fn GlobalSize(memory: Handle) callconv(.winapi) usize;
extern "user32" fn SetProcessDpiAwarenessContext(context: isize) callconv(.winapi) c_int;
extern "user32" fn RegisterClassExW(class: *const WindowClass) callconv(.winapi) u16;
extern "user32" fn UnregisterClassW(name: [*:0]const u16, instance: ?Handle) callconv(.winapi) c_int;
extern "user32" fn CreateWindowExW(extended_style: u32, class: [*:0]const u16, title: [*:0]const u16, style: u32, x: c_int, y: c_int, width: c_int, height: c_int, parent: ?Handle, menu: ?Handle, instance: ?Handle, context: ?*anyopaque) callconv(.winapi) ?Handle;
extern "user32" fn DestroyWindow(window: Handle) callconv(.winapi) c_int;
extern "user32" fn ShowWindow(window: Handle, command: c_int) callconv(.winapi) c_int;
extern "user32" fn SetWindowPos(window: Handle, after: ?Handle, x: c_int, y: c_int, width: c_int, height: c_int, flags: u32) callconv(.winapi) c_int;
extern "user32" fn SetWindowTextW(window: Handle, text: [*:0]const u16) callconv(.winapi) c_int;
extern "user32" fn GetDpiForWindow(window: Handle) callconv(.winapi) u32;
extern "user32" fn AdjustWindowRectExForDpi(rect: *Rect, style: u32, has_menu: c_int, extended_style: u32, dpi: u32) callconv(.winapi) c_int;
extern "user32" fn GetClientRect(window: Handle, rect: *Rect) callconv(.winapi) c_int;
extern "user32" fn IsIconic(window: Handle) callconv(.winapi) c_int;
extern "user32" fn DefWindowProcW(window: Handle, message: u32, wide: usize, long: isize) callconv(.winapi) isize;
extern "user32" fn PeekMessageW(message: *Message, window: ?Handle, first: u32, last: u32, flags: u32) callconv(.winapi) c_int;
extern "user32" fn DispatchMessageW(message: *const Message) callconv(.winapi) isize;
extern "user32" fn MsgWaitForMultipleObjectsEx(count: u32, handles: [*]const Handle, milliseconds: u32, wake_mask: u32, flags: u32) callconv(.winapi) u32;
extern "user32" fn SetTimer(window: Handle, id: usize, milliseconds: u32, procedure: ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn KillTimer(window: Handle, id: usize) callconv(.winapi) c_int;
extern "user32" fn SystemParametersInfoW(action: u32, parameter: u32, value: *u32, flags: u32) callconv(.winapi) c_int;
extern "user32" fn LoadCursorW(instance: ?Handle, id: usize) callconv(.winapi) ?Handle;
extern "user32" fn SetCursor(cursor: ?Handle) callconv(.winapi) ?Handle;
extern "user32" fn TrackMouseEvent(track: *TrackMouse) callconv(.winapi) c_int;
extern "user32" fn SetCapture(window: Handle) callconv(.winapi) ?Handle;
extern "user32" fn ReleaseCapture() callconv(.winapi) c_int;
extern "user32" fn GetKeyState(virtual: c_int) callconv(.winapi) i16;
extern "user32" fn MapVirtualKeyW(code: u32, kind: u32) callconv(.winapi) u32;
extern "user32" fn OpenClipboard(window: Handle) callconv(.winapi) c_int;
extern "user32" fn CloseClipboard() callconv(.winapi) c_int;
extern "user32" fn EmptyClipboard() callconv(.winapi) c_int;
extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?Handle;
extern "user32" fn SetClipboardData(format: u32, memory: Handle) callconv(.winapi) ?Handle;
extern "user32" fn GetDC(window: Handle) callconv(.winapi) ?Handle;
extern "user32" fn ReleaseDC(window: Handle, target: Handle) callconv(.winapi) c_int;
extern "user32" fn BeginPaint(window: Handle, paint: *Paint) callconv(.winapi) ?Handle;
extern "user32" fn EndPaint(window: Handle, paint: *const Paint) callconv(.winapi) c_int;
extern "gdi32" fn CreateCompatibleDC(target: ?Handle) callconv(.winapi) ?Handle;
extern "gdi32" fn DeleteDC(target: Handle) callconv(.winapi) c_int;
extern "gdi32" fn CreateDIBSection(target: ?Handle, info: *const BitmapInfo, usage: u32, bits: *?*anyopaque, section: ?Handle, offset: u32) callconv(.winapi) ?Handle;
extern "gdi32" fn SelectObject(target: Handle, object: Handle) callconv(.winapi) ?Handle;
extern "gdi32" fn DeleteObject(object: Handle) callconv(.winapi) c_int;
extern "gdi32" fn BitBlt(target: Handle, x: c_int, y: c_int, width: c_int, height: c_int, source: Handle, source_x: c_int, source_y: c_int, operation: u32) callconv(.winapi) c_int;
extern "gdi32" fn GdiFlush() callconv(.winapi) c_int;
