const std = @import("std");
const Io = std.Io;
const dom = @import("dom.zig");
const net = @import("net.zig");
const Browser = @import("Browser.zig");
const wayland = @import("wayland.zig");
const Canvas = @import("Canvas.zig");
const Library = @import("font/Library.zig");
const Page = @import("Page.zig");
const css = @import("css/style.zig");
const Painter = @import("paint.zig").Painter;

const usage =
    \\Usage: browser [options] [url or file]
    \\
    \\  --screenshot FILE  Render to a PNG instead of opening a window
    \\  --size WxH         Window or viewport size in CSS pixels (default 1000x800)
    \\  --scale N          Device pixels per CSS pixel for screenshots (default 1)
    \\  --full             Make the screenshot as tall as the page
    \\  --dump-dom         Print the parsed document tree
    \\  --dump-layout      Print the position and size of every box
    \\  --timings          Report how long each stage of a screenshot took
    \\  --help             Show this text
    \\
;

const Options = struct {
    url: []const u8 = "about:home",
    screenshot: ?[]const u8 = null,
    width: u32 = 1000,
    height: u32 = 800,
    scale: f32 = 1,
    full: bool = false,
    dump_dom: bool = false,
    dump_layout: bool = false,
    timings: bool = false,

    fn viewport(o: Options) css.Viewport {
        return .{ .width = @floatFromInt(o.width), .height = @floatFromInt(o.height) };
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &stdout_buffer);

    var options: Options = .{};
    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const eql = std.mem.eql;
        if (eql(u8, arg, "--help")) {
            try stdout.interface.writeAll(usage);
            return stdout.interface.flush();
        } else if (eql(u8, arg, "--full")) {
            options.full = true;
        } else if (eql(u8, arg, "--dump-dom")) {
            options.dump_dom = true;
        } else if (eql(u8, arg, "--dump-layout")) {
            options.dump_layout = true;
        } else if (eql(u8, arg, "--timings")) {
            options.timings = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            i += 1;
            if (i >= args.len) std.process.fatal("{s} needs a value\n{s}", .{ arg, usage });
            const value = args[i];
            if (eql(u8, arg, "--screenshot")) {
                options.screenshot = value;
            } else if (eql(u8, arg, "--scale")) {
                options.scale = std.fmt.parseFloat(f32, value) catch 0;
                if (!(options.scale >= 0.25 and options.scale <= 8)) std.process.fatal("--scale must be between 0.25 and 8", .{});
            } else if (eql(u8, arg, "--size")) {
                const w, const h = std.mem.cutScalar(u8, value, 'x') orelse std.process.fatal("--size must look like 1000x800", .{});
                options.width = std.fmt.parseInt(u32, w, 10) catch 0;
                options.height = std.fmt.parseInt(u32, h, 10) catch 0;
                if (options.width == 0 or options.height == 0 or options.width > 16384 or options.height > 16384) {
                    std.process.fatal("--size must be between 1x1 and 16384x16384", .{});
                }
            } else std.process.fatal("unknown option {s}\n{s}", .{ arg, usage });
        } else {
            options.url = try net.fromUserInput(arena, io, arg);
        }
    }

    var client: std.http.Client = .{ .allocator = init.gpa, .io = io };
    defer client.deinit();
    try client.initDefaultProxies(arena, init.environ_map);

    if (options.dump_dom) {
        const page = try Page.load(init.gpa, &client, options.url, options.viewport());
        defer page.deinit();
        try dom.dump(page.document.root, &stdout.interface);
        return stdout.interface.flush();
    }
    const start = Io.Clock.awake.now(io);
    const lib = try Library.init(init.gpa, io, init.environ_map);
    defer lib.deinit();
    if (options.dump_layout) {
        const page = try Page.load(init.gpa, &client, options.url, options.viewport());
        defer page.deinit();
        try page.relayout(lib, options.viewport());
        try page.tree.dump(&stdout.interface);
        return stdout.interface.flush();
    }
    if (options.screenshot) |path| {
        try screenshot(init, &client, lib, options, path, start);
        return;
    }
    const window = wayland.Window.open(init.gpa, io, init.environ_map, options.width, options.height) catch |err| switch (err) {
        error.NoWaylandDisplay => std.process.fatal("cannot connect to a Wayland compositor; use --screenshot to render without one", .{}),
        else => |e| return e,
    };
    defer window.close();
    try Browser.run(init.gpa, io, &client, lib, window, options.url);
}

fn screenshot(init: std.process.Init, client: *std.http.Client, lib: *Library, options: Options, path: []const u8, start: Io.Timestamp) !void {
    const io = init.io;
    const clock: Io.Clock = .awake;
    const fonts_done = clock.now(io);
    const page = try Page.load(init.gpa, client, options.url, options.viewport());
    defer page.deinit();
    const load_done = clock.now(io);
    try page.relayout(lib, options.viewport());
    const layout_done = clock.now(io);

    const css_height: f32 = if (options.full) @max(@as(f32, @floatFromInt(options.height)), page.tree.height) else @floatFromInt(options.height);
    const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(options.width)) * options.scale));
    const height: u32 = @intFromFloat(std.math.clamp(@ceil(css_height * options.scale), 1, 32768));
    const pixels = try init.gpa.alloc(u32, @as(usize, width) * height);
    defer init.gpa.free(pixels);
    var canvas: Canvas = .init(pixels, width, height);
    var painter: Painter = .{ .canvas = &canvas, .lib = lib, .scale = options.scale };
    try painter.document(page.tree);
    const paint_done = clock.now(io);

    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try canvas.writePng(init.gpa, &writer.interface);
    try writer.interface.flush();

    if (options.timings) std.debug.print("fonts {f}, load {f}, style+layout {f}, paint {f}\n", .{
        start.durationTo(fonts_done),
        fonts_done.durationTo(load_done),
        load_done.durationTo(layout_done),
        layout_done.durationTo(paint_done),
    });
}

test {
    _ = @import("dom.zig");
    _ = @import("html/entities.zig");
    _ = @import("html/Tokenizer.zig");
    _ = @import("html/TreeBuilder.zig");
    _ = @import("css/parser.zig");
    _ = @import("css/selector.zig");
    _ = @import("css/color.zig");
    _ = @import("css/values.zig");
    _ = @import("css/media.zig");
    _ = @import("css/style.zig");
    _ = @import("Rasterizer.zig");
    _ = @import("EdgeClipper.zig");
    _ = @import("Stroker.zig");
    _ = @import("image/svg.zig");
    _ = @import("font/TrueType.zig");
    _ = @import("font/AutoHinter.zig");
    _ = @import("font/Cff2.zig");
    _ = @import("font/emoji.zig");
    _ = @import("Path.zig");
    _ = @import("image/png.zig");
    _ = @import("font/Library.zig");
    _ = @import("Canvas.zig");
    _ = @import("layout.zig");
    _ = @import("net.zig");
    _ = @import("Page.zig");
    _ = @import("Browser.zig");
    _ = @import("keys.zig");
}
