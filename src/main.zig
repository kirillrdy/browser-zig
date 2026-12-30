const std = @import("std");
const Io = std.Io;
const net = @import("net.zig");
const Browser = @import("Browser.zig");
const platform = @import("platform.zig");
const Canvas = @import("Canvas.zig");
const Library = @import("font/Library.zig");
const Engine = @import("web/Engine.zig");
const css = @import("css/style.zig");
const Player = @import("media/Player.zig");
const Painter = @import("paint.zig").Painter;
const Profile = @import("Profile.zig");

const usage = "Usage: browser [--profile FOLDER] [--screenshot FILE] [url or file]...\n";

const width = 1000;
const height = 800;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var inputs: std.ArrayList([]const u8) = .empty;
    defer inputs.deinit(gpa);
    var screenshot_path: ?[]const u8 = null;
    var profile_path: ?[]const u8 = null;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--screenshot")) {
            screenshot_path = args.next() orelse std.process.fatal("--screenshot needs a file\n{s}", .{usage});
        } else if (std.mem.eql(u8, arg, "--profile")) {
            profile_path = args.next() orelse std.process.fatal("--profile needs a folder\n{s}", .{usage});
        } else if (std.mem.startsWith(u8, arg, "--")) {
            std.process.fatal("unknown option {s}\n{s}", .{ arg, usage });
        } else {
            try inputs.append(gpa, arg);
        }
    }
    if (inputs.items.len == 0) try inputs.append(gpa, "about:home");

    var client: net.Pool = .init(gpa, io);
    defer client.deinit();
    defer for ([_]?*std.http.Client.Proxy{ client.http.http_proxy, client.http.https_proxy }) |proxy| if (proxy) |p| {
        if (p.authorization) |a| gpa.free(a);
        gpa.free(p.host.bytes);
        gpa.destroy(p);
    };
    try client.http.initDefaultProxies(gpa, init.environ_map);

    const lib = try Library.init(gpa, io, init.environ_map);
    defer lib.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const urls = inputs.items;
    for (urls) |*url| url.* = try net.fromUserInput(arena.allocator(), io, url.*);
    const profile: Profile = if (profile_path) |p| try .at(arena.allocator(), p) else if (screenshot_path != null) .{} else try .ofUser(arena.allocator(), init.environ_map);
    client.cache = profile.openCache(gpa, io);
    defer if (client.cache) |c| c.close();
    if (screenshot_path) |path| return screenshot(gpa, io, &client, lib, profile, urls[urls.len - 1], path);

    const window = platform.Window.open(gpa, io, init.environ_map, width, height) catch |err| switch (err) {
        error.NoDisplay => if (platform.is_windows) std.process.fatal("there is no window on Windows yet; use --screenshot", .{}) else std.process.fatal("cannot connect to {s}; use --screenshot to render without one", .{if (platform.is_darwin) "the screen" else "a Wayland compositor"}),
        else => |e| return e,
    };
    defer window.close();
    var path_buffer: [Io.net.UnixAddress.max_len]u8 = undefined;
    const sound = Player.Sound.find(io, init.environ_map, &path_buffer);
    try Browser.run(gpa, io, &client, lib, window, if (sound) |*s| s else null, profile, urls);
}

fn screenshot(gpa: std.mem.Allocator, io: Io, client: *net.Pool, lib: *Library, profile: Profile, url: []const u8, path: []const u8) !void {
    const viewport: css.Viewport = .{ .width = width, .height = height };
    const engine = try Engine.create(gpa, io, client, lib, null);
    defer engine.destroy();
    profile.open(engine);
    defer Profile.save(engine);
    const page = try engine.open(url, viewport);
    const start = engine.now();
    var settled: ?f64 = null;
    while (engine.now() - start < 30_000) {
        try engine.turn();
        if (page.loader.phase == .complete) {
            const at = settled orelse engine.now();
            settled = at;
            const waited = engine.now() - at;
            const idle = engine.timeout() == null or waited > 1000;
            if (idle and engine.loads.items.len == 0 and engine.data.saves.items.len == 0 and !engine.hasBusyWorkers() or waited > 10_000) break;
        }
        const wait = @min(5, @ceil(engine.timeout() orelse 5));
        if (wait > 0) try io.sleep(.fromMilliseconds(@intFromFloat(wait)), .awake);
    }
    try page.ensureLayout();

    const full_height: u32 = @intFromFloat(std.math.clamp(@ceil(page.tree.height), height, 32768));
    const pixels = try gpa.alloc(u32, @as(usize, width) * full_height);
    defer gpa.free(pixels);
    var canvas: Canvas = .init(pixels, width, full_height);
    var painter: Painter = .{ .canvas = &canvas, .lib = lib, .scale = 1, .stage = engine.stage.begin(engine.now()) };
    try painter.document(page.tree);

    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try canvas.writePng(gpa, &writer.interface);
    try writer.interface.flush();
}

test {
    _ = @import("Arena.zig");
    _ = @import("base64.zig");
    _ = @import("brotli.zig");
    _ = @import("font/WebFonts.zig");
    _ = @import("net/Connection.zig");
    _ = @import("net/EventStream.zig");
    _ = @import("net/WebSocket.zig");
    _ = @import("net/deflate.zig");
    _ = @import("net/Http2.zig");
    _ = @import("net/Cache.zig");
    _ = @import("storage/journal.zig");
    _ = @import("storage/test.zig");
    _ = @import("net/Tls.zig");
    _ = @import("net/hpack.zig");
    _ = @import("gl/Compiler.zig");
    _ = @import("gl/Drawing.zig");
    _ = @import("dom.zig");
    _ = @import("Index.zig");
    _ = @import("html/entities.zig");
    _ = @import("html/Tokenizer.zig");
    _ = @import("html/TreeBuilder.zig");
    _ = @import("css/parser.zig");
    _ = @import("css/selector.zig");
    _ = @import("css/color.zig");
    _ = @import("css/values.zig");
    _ = @import("css/media.zig");
    _ = @import("css/multicol.zig");
    _ = @import("css/style.zig");
    _ = @import("css/cascade.zig");
    _ = @import("image/avif.zig");
    _ = @import("image/gif.zig");
    _ = @import("image/ico.zig");
    _ = @import("image/jpeg.zig");
    _ = @import("media/Player.zig");
    _ = @import("media/Track.zig");
    _ = @import("media/WebM.zig");
    _ = @import("media/Mp4.zig");
    _ = @import("media/stretch.zig");
    _ = @import("media/controls.zig");
    _ = @import("media/av1/Decoder.zig");
    _ = @import("media/aac/Decoder.zig");
    _ = @import("media/aac/Transform.zig");
    _ = @import("media/aac/Resampler.zig");
    _ = @import("media/h264/Bits.zig");
    _ = @import("media/h264/Decoder.zig");
    _ = @import("media/h264/transform.zig");
    _ = @import("media/h264/filter.zig");
    _ = @import("web/ImportMap.zig");
    _ = @import("web/media.zig");
    _ = @import("web/Sketch.zig");
    _ = @import("js/js.zig");
    _ = @import("web/url.zig");
    _ = @import("web/test.zig");
    _ = @import("web/columns_test.zig");
    _ = @import("web/text_test.zig");
    _ = @import("web/transitions_test.zig");
    _ = @import("web/threads/threads_test.zig");
    _ = @import("Rasterizer.zig");
    _ = @import("Stroker.zig");
    _ = @import("image/svg.zig");
    _ = @import("font/TrueType.zig");
    _ = @import("font/AutoHinter.zig");
    _ = @import("font/Cff.zig");
    _ = @import("font/Variations.zig");
    _ = @import("font/Text.zig");
    _ = @import("font/shape/Shaper.zig");
    _ = @import("font/shape/Tables.zig");
    _ = @import("font/shape/unicode.zig");
    _ = @import("font/graphemes.zig");
    _ = @import("css/font_features.zig");
    _ = @import("layout/bidi.zig");
    _ = @import("font/emoji.zig");
    _ = @import("Path.zig");
    _ = @import("image/png.zig");
    _ = @import("image/Animation.zig");
    _ = @import("Image.zig");
    _ = @import("image/webp.zig");
    _ = @import("image/webp/filters.zig");
    _ = @import("image/webp/vp8l.zig");
    _ = @import("font/Library.zig");
    _ = @import("Canvas.zig");
    _ = @import("layout.zig");
    _ = @import("net.zig");
    _ = @import("Cookies.zig");
    _ = @import("Page.zig");
    _ = @import("Browser.zig");
    _ = platform;
    // It plays the part of a Wayland compositor.
    if (!platform.is_darwin and !platform.is_windows) _ = @import("browser_test.zig");
    _ = @import("Tab.zig");
    _ = @import("TabStrip.zig");
    _ = @import("TextField.zig");
    _ = @import("web/tabs.zig");
    _ = @import("keys.zig");
}
