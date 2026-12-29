//! A window on macOS. It calls AppKit through the runtime of Objective-C, which is a C library.

const std = @import("std");
const builtin = @import("builtin");
const Canvas = @import("Canvas.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Event = platform.Event;
const Cursor = platform.Cursor;

const Id = *anyopaque;
const Sel = *opaque {};
const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };

extern "c" fn objc_msgSend() void;
extern "c" fn objc_msgSend_stret() void;
extern "c" fn objc_getClass(name: [*:0]const u8) ?Id;
extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
extern "c" fn objc_allocateClassPair(superclass: Id, name: [*:0]const u8, extra: usize) ?Id;
extern "c" fn objc_registerClassPair(class: Id) void;
extern "c" fn class_addMethod(class: Id, name: Sel, function: *const anyopaque, types: [*:0]const u8) bool;
extern "c" fn objc_autoreleasePoolPush() ?*anyopaque;
extern "c" fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;

extern "c" const NSDefaultRunLoopMode: Id;
extern "c" const NSRunLoopCommonModes: Id;
extern "c" const NSEventTrackingRunLoopMode: Id;
extern "c" const kCAGravityTopLeft: Id;

extern "c" fn CFRelease(object: Id) void;
extern "c" fn CFRunLoopGetMain() Id;
extern "c" fn CFRunLoopAddSource(loop: Id, source: Id, mode: Id) void;
extern "c" fn CFRunLoopAddTimer(loop: Id, timer: Id, mode: Id) void;
extern "c" fn CFRunLoopTimerCreate(allocator: ?Id, first: f64, interval: f64, flags: c_ulong, order: c_long, call: *const fn (Id, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) ?Id;
extern "c" fn CFRunLoopTimerInvalidate(timer: Id) void;
extern "c" fn CFFileDescriptorCreate(allocator: ?Id, fd: c_int, close: u8, call: *const fn (Id, c_ulong, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) ?Id;
extern "c" fn CFFileDescriptorCreateRunLoopSource(allocator: ?Id, descriptor: Id, order: c_long) ?Id;
extern "c" fn CFFileDescriptorEnableCallBacks(descriptor: Id, types: c_ulong) void;
extern "c" fn CFFileDescriptorInvalidate(descriptor: Id) void;

extern "c" const kIOSurfaceWidth: Id;
extern "c" const kIOSurfaceHeight: Id;
extern "c" const kIOSurfaceBytesPerElement: Id;
extern "c" const kIOSurfaceBytesPerRow: Id;
extern "c" const kIOSurfacePixelFormat: Id;
extern "c" const kIOSurfaceColorSpace: Id;
extern "c" const kCGColorSpaceSRGB: Id;
extern "c" fn IOSurfaceCreate(properties: Id) ?Id;
extern "c" fn IOSurfaceGetBaseAddress(surface: Id) [*]align(16) u8;
extern "c" fn IOSurfaceGetBytesPerRow(surface: Id) usize;
extern "c" fn IOSurfaceIsInUse(surface: Id) u8;
extern "c" fn IOSurfaceLock(surface: Id, options: u32, seed: ?*u32) c_int;
extern "c" fn IOSurfaceUnlock(surface: Id, options: u32, seed: ?*u32) c_int;
extern "c" fn IOSurfaceSetValue(surface: Id, key: Id, value: Id) void;
extern "c" fn CGColorSpaceCreateWithName(name: Id) ?Id;
extern "c" fn CGColorSpaceCopyPropertyList(space: Id) ?Id;

/// Sends a message to an object. The arguments must have the exact types that the method takes.
fn send(comptime Result: type, target: Id, comptime name: [:0]const u8, args: anytype) Result {
    // Only Intel has a separate function for results that do not fit in registers.
    const function: *const anyopaque = if (builtin.cpu.arch == .x86_64 and @sizeOf(Result) > 16) &objc_msgSend_stret else &objc_msgSend;
    const s = sel_registerName(name);
    const A = @TypeOf(args);
    return switch (args.len) {
        0 => @as(*const fn (Id, Sel) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s),
        1 => @as(*const fn (Id, Sel, Arg(A, 0)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0]),
        2 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1]),
        3 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1], args[2]),
        4 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2), Arg(A, 3)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1], args[2], args[3]),
        9 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2), Arg(A, 3), Arg(A, 4), Arg(A, 5), Arg(A, 6), Arg(A, 7), Arg(A, 8)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8]),
        else => @compileError("unsupported number of arguments"),
    };
}

fn Arg(comptime Args: type, comptime index: usize) type {
    return @TypeOf(@as(Args, undefined)[index]);
}

fn class(comptime name: [:0]const u8) Id {
    return objc_getClass(name) orelse @panic("AppKit lacks the class " ++ name);
}

fn string(text: [:0]const u8) Id {
    return send(Id, class("NSString"), "stringWithUTF8String:", .{text.ptr});
}

pub const Buffer = struct {
    surface: Id,
    /// Includes some pixels on the right that do not show, because rows have to be aligned.
    width: u32,
    height: u32,
    /// Which state of the window it shows.
    content: u32 = 0,
    top_content: u32 = 0,
    chrome_content: u32 = 0,

    pub fn pixels(b: *Buffer) []u32 {
        const bytes = IOSurfaceGetBaseAddress(b.surface);
        return @as([*]u32, @ptrCast(bytes))[0 .. @as(usize, b.width) * b.height];
    }
};

/// The methods of Objective-C find the window here.
var the_window: ?*Window = null;

pub const Window = struct {
    gpa: Allocator,
    events: std.ArrayList(Event) = .empty,
    buffers: std.ArrayList(*Buffer) = .empty,
    /// The last one presented, which may not count as in use yet.
    shown: ?*Buffer = null,
    width: u32,
    height: u32,
    scale: u32 = 1,

    app: Id,
    window: Id,
    view: Id,
    layer: Id,
    /// Tells when the screen can take another frame. Before macOS 14 there is none.
    display_link: ?Id = null,
    is_frame_pending: bool = false,
    tracking_timer: ?Id = null,
    descriptor: ?Id = null,
    redraw: ?platform.Redraw = null,
    /// What went wrong while macOS was calling us.
    failure: ?anyerror = null,
    cursor: Cursor = .default,
    clipboard: std.ArrayList(u8) = .empty,
    /// The button that a press of the left one with the control key stands for.
    left_button: u32 = 0,

    pub fn open(gpa: Allocator, _: Io, _: *const std.process.Environ.Map, width: u32, height: u32) !*Window {
        std.debug.assert(the_window == null);
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const app = send(?Id, class("NSApplication"), "sharedApplication", .{}) orelse return error.NoDisplay;
        if (send(?Id, class("NSScreen"), "mainScreen", .{}) == null) return error.NoDisplay;
        _ = send(bool, app, "setActivationPolicy:", .{@as(c_long, 0)});

        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        const frame: Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) } };
        const titled_closable_miniaturizable_resizable: c_ulong = 0xF;
        const window = send(Id, send(Id, class("NSWindow"), "alloc", .{}), "initWithContentRect:styleMask:backing:defer:", .{ frame, titled_closable_miniaturizable_resizable, @as(c_ulong, 2), false });
        const view = send(Id, send(Id, try viewClass(), "alloc", .{}), "initWithFrame:", .{frame});
        const layer = send(Id, send(Id, class("CALayer"), "alloc", .{}), "init", .{});
        w.* = .{ .gpa = gpa, .width = width, .height = height, .app = app, .window = window, .view = view, .layer = layer };
        the_window = w;

        send(void, layer, "setOpaque:", .{true});
        send(void, layer, "setMasksToBounds:", .{true});
        send(void, layer, "setContentsGravity:", .{kCAGravityTopLeft});
        // In this order, the view leaves the content of the layer to us.
        send(void, view, "setLayer:", .{layer});
        send(void, view, "setWantsLayer:", .{true});
        const entered_moved_cursor_active_app_visible: c_ulong = 0x01 | 0x02 | 0x04 | 0x40 | 0x200;
        const area = send(Id, send(Id, class("NSTrackingArea"), "alloc", .{}), "initWithRect:options:owner:userInfo:", .{ frame, entered_moved_cursor_active_app_visible, view, @as(?Id, null) });
        send(void, view, "addTrackingArea:", .{area});
        send(void, area, "release", .{});

        send(void, window, "setReleasedWhenClosed:", .{false});
        send(void, window, "setTabbingMode:", .{@as(c_long, 2)});
        send(void, window, "setContentMinSize:", .{Size{ .width = 300, .height = 150 }});
        send(void, window, "setTitle:", .{string("Browser")});
        send(void, window, "setContentView:", .{view});
        _ = send(bool, window, "makeFirstResponder:", .{view});
        send(void, window, "setDelegate:", .{view});
        send(void, app, "setDelegate:", .{view});
        addMenu(app);
        send(void, app, "finishLaunching", .{});
        send(void, window, "center", .{});
        send(void, window, "makeKeyAndOrderFront:", .{@as(?Id, null)});
        send(void, app, "activateIgnoringOtherApps:", .{true});

        const loop = CFRunLoopGetMain();
        if (send(bool, view, "respondsToSelector:", .{sel_registerName("displayLinkWithTarget:selector:")})) {
            const link = send(Id, send(Id, view, "displayLinkWithTarget:selector:", .{ view, sel_registerName("frameShown:") }), "retain", .{});
            send(void, link, "setPaused:", .{true});
            send(void, link, "addToRunLoop:forMode:", .{ send(Id, class("NSRunLoop"), "mainRunLoop", .{}), NSRunLoopCommonModes });
            w.display_link = link;
        }
        if (CFRunLoopTimerCreate(null, 0, 1.0 / 60.0, 0, 0, trackingTick, null)) |timer| {
            CFRunLoopAddTimer(loop, timer, NSEventTrackingRunLoopMode);
            w.tracking_timer = timer;
        }

        w.measure();
        const delay = send(f64, class("NSEvent"), "keyRepeatDelay", .{});
        const interval = send(f64, class("NSEvent"), "keyRepeatInterval", .{});
        // Without repetition the interval is huge.
        w.emit(.{ .repeat_info = .{
            .rate = if (interval > 0.001 and interval < 10) @intFromFloat(@round(1 / interval)) else 0,
            .delay_ms = @intFromFloat(std.math.clamp(delay * 1000, 1, 10_000)),
        } });
        return w;
    }

    pub fn close(w: *Window) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        the_window = null;
        if (w.tracking_timer) |timer| {
            CFRunLoopTimerInvalidate(timer);
            CFRelease(timer);
        }
        if (w.descriptor) |d| {
            CFFileDescriptorInvalidate(d);
            CFRelease(d);
        }
        if (w.display_link) |link| {
            send(void, link, "invalidate", .{});
            send(void, link, "release", .{});
        }
        send(void, w.app, "setDelegate:", .{@as(?Id, null)});
        send(void, w.window, "setDelegate:", .{@as(?Id, null)});
        send(void, w.window, "close", .{});
        send(void, w.window, "release", .{});
        send(void, w.view, "release", .{});
        send(void, w.layer, "release", .{});
        for (w.buffers.items) |b| w.free(b);
        w.buffers.deinit(w.gpa);
        w.events.deinit(w.gpa);
        w.clipboard.deinit(w.gpa);
        w.gpa.destroy(w);
    }

    pub fn setTitle(w: *Window, title: []const u8) !void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const utf8: c_ulong = 4;
        const text = send(?Id, send(Id, class("NSString"), "alloc", .{}), "initWithBytes:length:encoding:", .{ title.ptr, @as(c_ulong, title.len), utf8 });
        send(void, w.window, "setTitle:", .{text orelse string("Browser")});
        if (text) |t| send(void, t, "release", .{});
    }

    pub fn setCursor(w: *Window, cursor: Cursor) !void {
        if (w.cursor == cursor) return;
        w.cursor = cursor;
        w.showCursor();
    }

    pub fn copy(_: *Window, text: []const u8) !void {
        writeClipboard(text);
    }

    /// The text stays valid until the next call.
    pub fn paste(w: *Window) ![]const u8 {
        w.clipboard.clearRetainingCapacity();
        const text = try readClipboard(w.gpa) orelse return "";
        defer w.gpa.free(text);
        try w.clipboard.appendSlice(w.gpa, text);
        return w.clipboard.items;
    }

    fn showCursor(w: *Window) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const NSCursor = class("NSCursor");
        const cursor = switch (w.cursor) {
            .default => send(Id, NSCursor, "arrowCursor", .{}),
            .pointer => send(Id, NSCursor, "pointingHandCursor", .{}),
            .text => send(Id, NSCursor, "IBeamCursor", .{}),
        };
        send(void, cursor, "set", .{});
    }

    /// Returns null when it is too early for another frame. An event tells when to try again.
    pub fn acquire(w: *Window) !?*Buffer {
        if (w.is_frame_pending) return null;
        // Core Animation wants rows of a multiple of 64 bytes.
        const width = std.mem.alignForward(u32, w.width * w.scale, 16);
        const height = w.height * w.scale;
        var i: usize = 0;
        while (i < w.buffers.items.len) {
            const b = w.buffers.items[i];
            if (b.width != width or b.height != height) {
                // The layer has its own reference.
                if (w.shown == b) w.shown = null;
                _ = w.buffers.swapRemove(i);
                w.free(b);
            } else if (b == w.shown or IOSurfaceIsInUse(b.surface) != 0) {
                i += 1;
            } else return try lock(b);
        }
        if (w.buffers.items.len >= 4 and w.display_link != null) {
            w.awaitFrame();
            return null;
        }
        try w.buffers.ensureUnusedCapacity(w.gpa, 1);
        const b = try w.createBuffer(width, height);
        w.buffers.appendAssumeCapacity(b);
        return try lock(b);
    }

    fn lock(b: *Buffer) !*Buffer {
        if (IOSurfaceLock(b.surface, 0, null) != 0) return error.CannotLockSurface;
        return b;
    }

    fn createBuffer(w: *Window, width: u32, height: u32) !*Buffer {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const properties = send(Id, class("NSMutableDictionary"), "dictionary", .{});
        const bgra = 0x42475241;
        for ([_]Id{ kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfacePixelFormat }, [_]c_longlong{ width, height, 4, @as(c_longlong, width) * 4, bgra }) |key, value| {
            send(void, properties, "setObject:forKey:", .{ send(Id, class("NSNumber"), "numberWithLongLong:", .{value}), key });
        }
        const b = try w.gpa.create(Buffer);
        errdefer w.gpa.destroy(b);
        b.* = .{ .surface = IOSurfaceCreate(properties) orelse return error.OutOfMemory, .width = width, .height = height };
        errdefer CFRelease(b.surface);
        if (IOSurfaceGetBytesPerRow(b.surface) != @as(usize, width) * 4) return error.UnsupportedSurface;
        if (CGColorSpaceCreateWithName(kCGColorSpaceSRGB)) |space| {
            defer CFRelease(space);
            if (CGColorSpaceCopyPropertyList(space)) |list| {
                defer CFRelease(list);
                IOSurfaceSetValue(b.surface, kIOSurfaceColorSpace, list);
            }
        }
        return b;
    }

    fn free(w: *Window, b: *Buffer) void {
        CFRelease(b.surface);
        w.gpa.destroy(b);
    }

    /// Gives back a buffer without showing it.
    pub fn discard(_: *Window, b: *Buffer) void {
        _ = IOSurfaceUnlock(b.surface, 0, null);
    }

    pub fn present(w: *Window, b: *Buffer, _: Canvas.Rect) !void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        _ = IOSurfaceUnlock(b.surface, 0, null);
        const CATransaction = class("CATransaction");
        send(void, CATransaction, "begin", .{});
        send(void, CATransaction, "setDisableActions:", .{true});
        send(void, w.layer, "setContentsScale:", .{@as(f64, @floatFromInt(w.scale))});
        send(void, w.layer, "setContents:", .{b.surface});
        send(void, CATransaction, "commit", .{});
        w.shown = b;
        w.awaitFrame();
    }

    fn awaitFrame(w: *Window) void {
        const link = w.display_link orelse return;
        w.is_frame_pending = true;
        send(void, link, "setPaused:", .{false});
    }

    pub fn flush(_: *Window) !void {}

    /// Waits for events, the signal or the end of the time, and adds what has happened to `events`.
    pub fn waitForEvents(w: *Window, wake: platform.Wake, timeout_ms: i32, redraw: platform.Redraw) !void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        w.redraw = redraw;
        defer w.redraw = null;
        if (w.descriptor == null) {
            const d = CFFileDescriptorCreate(null, wake.in, 0, woken, null) orelse return error.SystemResources;
            w.descriptor = d;
            const source = CFFileDescriptorCreateRunLoopSource(null, d, 0) orelse return error.SystemResources;
            defer CFRelease(source);
            CFRunLoopAddSource(CFRunLoopGetMain(), source, NSDefaultRunLoopMode);
        }
        CFFileDescriptorEnableCallBacks(w.descriptor.?, 1);

        const NSDate = class("NSDate");
        const past = send(Id, NSDate, "distantPast", .{});
        const seconds = @as(f64, @floatFromInt(timeout_ms)) / 1000;
        var until = if (w.events.items.len > 0) past else send(Id, NSDate, "dateWithTimeIntervalSinceNow:", .{seconds});
        while (send(?Id, w.app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(c_ulonglong, std.math.maxInt(c_ulonglong)), until, NSDefaultRunLoopMode, true })) |event| {
            until = past;
            const key_up = 11;
            // The application swallows these while the command key is down.
            if (send(c_ulong, event, "type", .{}) == key_up and send(c_ulong, event, "modifierFlags", .{}) & Flag.command != 0) {
                send(void, w.window, "sendEvent:", .{event});
            } else send(void, w.app, "sendEvent:", .{event});
        }
        wake.clear();
        if (w.failure) |err| return err;
    }

    /// Makes `waitForEvents` return.
    fn interrupt(w: *Window) void {
        const application_defined: c_ulong = 15;
        const event = send(?Id, class("NSEvent"), "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:", .{
            application_defined, Point{ .x = 0, .y = 0 }, @as(c_ulong, 0), @as(f64, 0),    @as(c_long, 0),
            @as(?Id, null),      @as(c_short, 0),         @as(c_long, 0),  @as(c_long, 0),
        }) orelse return;
        send(void, w.app, "postEvent:atStart:", .{ event, false });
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
        const size = send(Rect, w.view, "bounds", .{}).size;
        const width: u32 = @intFromFloat(@max(1, @round(size.width)));
        const height: u32 = @intFromFloat(@max(1, @round(size.height)));
        const scale: u32 = @intFromFloat(std.math.clamp(@round(send(f64, w.window, "backingScaleFactor", .{})), 1, 8));
        if (width == w.width and height == w.height and scale == w.scale) return;
        w.width = width;
        w.height = height;
        w.scale = scale;
        w.emit(.resize);
        // The new size should show together with the new frame of the window.
        w.is_frame_pending = false;
        w.drawNow();
    }

    fn pointerMoved(w: *Window, event: Id) void {
        const at = send(Point, w.view, "convertPoint:fromView:", .{ send(Point, event, "locationInWindow", .{}), @as(?Id, null) });
        w.emit(.{ .pointer_move = .{ .x = @floatCast(at.x), .y = @floatCast(at.y) } });
    }

    fn setModifiers(w: *Window, flags: c_ulong) void {
        w.emit(.{ .modifiers = .{
            .shift = flags & Flag.shift != 0,
            .ctrl = flags & (Flag.control | Flag.command) != 0,
            .alt = flags & Flag.option != 0,
            .command = flags & Flag.command != 0,
        } });
    }
};

const text_type = "public.utf8-plain-text";

fn readClipboard(gpa: Allocator) Allocator.Error!?[]u8 {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    return readText(gpa, send(?Id, class("NSPasteboard"), "generalPasteboard", .{}) orelse return null);
}

fn writeClipboard(text: []const u8) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    writeText(send(?Id, class("NSPasteboard"), "generalPasteboard", .{}) orelse return, text);
}

fn readText(gpa: Allocator, board: Id) Allocator.Error!?[]u8 {
    const text = send(?Id, board, "stringForType:", .{string(text_type)}) orelse return null;
    const bytes = send(?[*:0]const u8, text, "UTF8String", .{}) orelse return null;
    return try gpa.dupe(u8, std.mem.span(bytes));
}

fn writeText(board: Id, text: []const u8) void {
    const utf8: c_ulong = 4;
    const copy = send(?Id, send(Id, class("NSString"), "alloc", .{}), "initWithBytes:length:encoding:", .{ text.ptr, @as(c_ulong, text.len), utf8 }) orelse return;
    defer send(void, copy, "release", .{});
    _ = send(c_long, board, "clearContents", .{});
    _ = send(bool, board, "setString:forType:", .{ copy, string(text_type) });
}

test "a clipboard keeps text" {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    // Not the one of the user
    const board = send(?Id, class("NSPasteboard"), "pasteboardWithUniqueName", .{}) orelse return error.SkipZigTest;
    defer send(void, board, "releaseGlobally", .{});
    try std.testing.expectEqual(null, try readText(std.testing.allocator, board));
    writeText(board, "p\u{e4}ss w\u{f6}rd\n\u{1F600}");
    const text = (try readText(std.testing.allocator, board)) orelse return error.SkipZigTest;
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("p\u{e4}ss w\u{f6}rd\n\u{1F600}", text);
}

const Flag = struct {
    const caps_lock = 1 << 16;
    const shift = 1 << 17;
    const control = 1 << 18;
    const option = 1 << 19;
    const command = 1 << 20;
};

fn woken(_: Id, _: c_ulong, _: ?*anyopaque) callconv(.c) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    if (the_window) |w| w.interrupt();
}

/// Called only while macOS keeps control, such as when the user drags an edge of the window.
fn trackingTick(_: Id, _: ?*anyopaque) callconv(.c) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    if (the_window) |w| w.drawNow();
}

fn addMenu(app: Id) void {
    const bar = newMenu("");
    const items = .{
        .{ "Hide Browser", "hide:", "h" },
        .{ "Quit Browser", "terminate:", "q" },
    };
    const window_items = .{
        .{ "Minimize", "performMiniaturize:", "m" },
        .{ "Zoom", "performZoom:", "" },
    };
    addSubmenu(bar, "Browser", items);
    addSubmenu(bar, "Window", window_items);
    send(void, app, "setMainMenu:", .{bar});
}

fn newMenu(title: [:0]const u8) Id {
    const menu = send(Id, send(Id, class("NSMenu"), "alloc", .{}), "initWithTitle:", .{string(title)});
    return send(Id, menu, "autorelease", .{});
}

fn addSubmenu(bar: Id, title: [:0]const u8, comptime items: anytype) void {
    const menu = newMenu(title);
    inline for (items) |item| {
        _ = send(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ string(item[0]), sel_registerName(item[1]), string(item[2]) });
    }
    const holder = send(Id, bar, "addItemWithTitle:action:keyEquivalent:", .{ string(title), @as(?Sel, null), string("") });
    send(void, holder, "setSubmenu:", .{menu});
}

/// The view is also the delegate of the window and the application.
fn viewClass() !Id {
    const name = "BrowserZigView";
    if (objc_getClass(name)) |c| return c;
    const c = objc_allocateClassPair(class("NSView"), name, 0) orelse return error.OutOfMemory;
    inline for (.{
        .{ "isFlipped", &yes, "B@:" },
        .{ "acceptsFirstResponder", &yes, "B@:" },
        .{ "mouseMoved:", &methods.pointerMoved, "v@:@" },
        .{ "mouseDragged:", &methods.pointerMoved, "v@:@" },
        .{ "rightMouseDragged:", &methods.pointerMoved, "v@:@" },
        .{ "otherMouseDragged:", &methods.pointerMoved, "v@:@" },
        .{ "mouseEntered:", &methods.pointerMoved, "v@:@" },
        .{ "mouseExited:", &methods.pointerLeft, "v@:@" },
        .{ "cursorUpdate:", &methods.cursorUpdate, "v@:@" },
        .{ "mouseDown:", &methods.buttonPressed, "v@:@" },
        .{ "rightMouseDown:", &methods.buttonPressed, "v@:@" },
        .{ "otherMouseDown:", &methods.buttonPressed, "v@:@" },
        .{ "mouseUp:", &methods.buttonReleased, "v@:@" },
        .{ "rightMouseUp:", &methods.buttonReleased, "v@:@" },
        .{ "otherMouseUp:", &methods.buttonReleased, "v@:@" },
        .{ "scrollWheel:", &methods.scrolled, "v@:@" },
        .{ "keyDown:", &methods.keyPressed, "v@:@" },
        .{ "keyUp:", &methods.keyReleased, "v@:@" },
        .{ "flagsChanged:", &methods.flagsChanged, "v@:@" },
        .{ "frameShown:", &methods.frameShown, "v@:@" },
        .{ "windowDidResize:", &methods.measure, "v@:@" },
        .{ "windowDidChangeBackingProperties:", &methods.measure, "v@:@" },
        .{ "windowDidResignKey:", &methods.keyboardLeft, "v@:@" },
        .{ "windowShouldClose:", &methods.shouldClose, "B@:@" },
        .{ "applicationShouldTerminate:", &methods.shouldTerminate, "Q@:@" },
    }) |method| {
        if (!class_addMethod(c, sel_registerName(method[0]), method[1], method[2])) return error.OutOfMemory;
    }
    objc_registerClassPair(c);
    return c;
}

fn yes(_: Id, _: Sel) callconv(.c) bool {
    return true;
}

const methods = struct {
    fn pointerMoved(_: Id, _: Sel, event: Id) callconv(.c) void {
        if (the_window) |w| w.pointerMoved(event);
    }

    fn pointerLeft(_: Id, _: Sel, _: Id) callconv(.c) void {
        if (the_window) |w| w.emit(.pointer_leave);
    }

    fn cursorUpdate(_: Id, _: Sel, _: Id) callconv(.c) void {
        if (the_window) |w| w.showCursor();
    }

    fn buttonPressed(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.pointerMoved(event);
        var number = buttonNumber(event);
        if (number == 0) {
            if (send(c_ulong, event, "modifierFlags", .{}) & Flag.control != 0) number = 1;
            w.left_button = number;
        }
        w.emit(.{ .button = .{ .code = first_button + number, .pressed = true } });
    }

    fn buttonReleased(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.pointerMoved(event);
        const number = buttonNumber(event);
        w.emit(.{ .button = .{ .code = first_button + if (number == 0) w.left_button else number, .pressed = false } });
    }

    /// Both systems count left, right, middle, back and forward.
    const first_button = @import("keys.zig").button_left;

    fn buttonNumber(event: Id) u32 {
        return @intCast(std.math.clamp(send(c_long, event, "buttonNumber", .{}), 0, 31));
    }

    fn scrolled(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        const pixels_per_line = 40;
        const distance = send(f64, event, "scrollingDeltaY", .{});
        const factor: f64 = if (send(bool, event, "hasPreciseScrollingDeltas", .{})) 1 else pixels_per_line;
        if (distance != 0) w.emit(.{ .scroll = @floatCast(-distance * factor) });
    }

    fn keyPressed(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        // The browser repeats keys itself.
        if (send(bool, event, "isARepeat", .{})) return;
        const code = linuxKey(send(c_ushort, event, "keyCode", .{})) orelse return;
        w.emit(.{ .key = .{ .code = code, .pressed = true } });
    }

    fn keyReleased(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        const code = linuxKey(send(c_ushort, event, "keyCode", .{})) orelse return;
        w.emit(.{ .key = .{ .code = code, .pressed = false } });
    }

    fn flagsChanged(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        const flags = send(c_ulong, event, "modifierFlags", .{});
        const code = send(c_ushort, event, "keyCode", .{});
        // The low bits tell the left and the right key apart.
        const mask: ?c_ulong = switch (code) {
            0x38 => 0x02,
            0x3C => 0x04,
            0x3B => 0x01,
            0x3E => 0x2000,
            0x3A => 0x20,
            0x3D => 0x40,
            0x39 => Flag.caps_lock,
            else => null,
        };
        if (mask) |m| w.emit(.{ .key = .{ .code = linuxKey(code).?, .pressed = flags & m != 0 } });
        w.setModifiers(flags);
    }

    fn keyboardLeft(_: Id, _: Sel, _: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.emit(.keyboard_leave);
        w.setModifiers(0);
    }

    fn frameShown(_: Id, _: Sel, link: Id) callconv(.c) void {
        const w = the_window orelse return;
        send(void, link, "setPaused:", .{true});
        w.is_frame_pending = false;
        w.emit(.frame);
        w.interrupt();
    }

    fn measure(_: Id, _: Sel, _: Id) callconv(.c) void {
        if (the_window) |w| w.measure();
    }

    fn shouldClose(_: Id, _: Sel, _: Id) callconv(.c) bool {
        if (the_window) |w| w.emit(.close);
        return false;
    }

    /// AppKit would exit right away, without saving anything. The browser quits by itself instead.
    fn shouldTerminate(_: Id, _: Sel, _: Id) callconv(.c) c_ulong {
        const w = the_window orelse return 1;
        w.emit(.close);
        w.interrupt();
        return 0;
    }
};

/// The codes of Linux for those of macOS, from 0
const linux_keys = [_]u8{
    30, 31,  32,  33,  35,  34,  44, 45,  46, 47,  86, 48,  16,  17,  18,  19,
    21, 20,  2,   3,   4,   5,   7,  6,   13, 10,  8,  12,  9,   11,  27,  24,
    22, 26,  23,  25,  28,  38,  36, 40,  37, 39,  43, 51,  53,  49,  50,  52,
    15, 57,  41,  14,  0,   1,   0,  0,   42, 58,  56, 29,  54,  100, 97,  0,
    0,  83,  0,   55,  0,   78,  0,  69,  0,  0,   0,  98,  96,  0,   74,  0,
    0,  117, 82,  79,  80,  81,  75, 76,  77, 71,  0,  72,  73,  0,   0,   0,
    63, 64,  65,  61,  66,  67,  0,  87,  0,  0,   0,  0,   0,   68,  0,   88,
    0,  0,   110, 102, 104, 111, 62, 107, 60, 109, 59, 105, 106, 108, 103,
};

fn linuxKey(code: c_ushort) ?u32 {
    if (code >= linux_keys.len or linux_keys[code] == 0) return null;
    return linux_keys[code];
}

test linuxKey {
    const keys = @import("keys.zig");
    // The codes of the keys on an American keyboard, row by row
    const codes = [_]c_ushort{
        0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D, 0x1B, 0x18,
        0x0C, 0x0D, 0x0E, 0x0F, 0x11, 0x10, 0x20, 0x22, 0x1F, 0x23, 0x21, 0x1E,
        0x00, 0x01, 0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x29, 0x27, 0x32,
        0x2A, 0x06, 0x07, 0x08, 0x09, 0x0B, 0x2D, 0x2E, 0x2B, 0x2F, 0x2C, 0x31,
    };
    for (codes, "1234567890-=qwertyuiop[]asdfghjkl;'`\\zxcvbnm,./ ") |code, c| {
        try std.testing.expectEqual(c, keys.character(linuxKey(code).?, false));
    }
    for ([_]c_ushort{ 0x7B, 0x7C, 0x7D, 0x7E, 0x24, 0x35, 0x33, 0x75, 0x60 }, [_]u32{ keys.left, keys.right, keys.down, keys.up, keys.enter, keys.esc, keys.backspace, keys.delete, keys.f5 }) |code, expected| {
        try std.testing.expectEqual(expected, linuxKey(code));
    }
}
