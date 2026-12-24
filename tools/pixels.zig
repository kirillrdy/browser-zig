//! Compares screenshots, to measure our rendering against another browser's.
//!
//!   pixels diff A.png B.png [OUT.png]     differences, and where they are
//!   pixels crop IN.png X Y W H ZOOM OUT.png
//!   pixels dump IN.png X Y W H [r|g|b|a]  one channel as numbers

const std = @import("std");
const Io = std.Io;
const png = @import("browser").png;
const Canvas = @import("browser").Canvas;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const Command = enum { diff, crop, dump };
    const command = (if (args.len > 3) std.meta.stringToEnum(Command, args[1]) else null) orelse
        std.process.fatal("usage: pixels diff|crop|dump ...", .{});
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};
    const a = try read(init.io, arena, args[2]);
    switch (command) {
        .diff => {
            const b = try read(init.io, arena, args[3]);
            if (a.width != b.width) std.process.fatal("widths differ: {d} and {d}", .{ a.width, b.width });
            if (a.height != b.height) try out.print("heights differ: {d} and {d}\n", .{ a.height, b.height });
            const height = @min(a.height, b.height);
            var count: usize = 0;
            var large: usize = 0;
            var worst: u32 = 0;
            var sum: u64 = 0;
            const result = try arena.alloc(u32, @as(usize, a.width) * height);
            // Consecutive differing rows form one band.
            var band: ?struct { top: usize, left: usize, right: usize, count: usize, max: u32 } = null;
            for (0..height + 1) |y| {
                var left: usize = a.width;
                var right: usize = 0;
                var row_count: usize = 0;
                var row_max: u32 = 0;
                if (y < height) for (0..a.width) |x| {
                    const i = y * a.width + x;
                    const d = distance(a.pixels[i], b.pixels[i]);
                    // Faint copy of the first image, with differences in red.
                    const gray = 200 + (a.pixels[i] >> 8 & 0xFF) * 55 / 255;
                    result[i] = if (d == 0) 0xFF000000 | gray * 0x10101 else 0xFFFF0000 | (200 -| d * 4) * 0x101;
                    if (d == 0) continue;
                    left = @min(left, x);
                    right = @max(right, x + 1);
                    row_count += 1;
                    row_max = @max(row_max, d);
                    sum += d;
                    if (d > 16) large += 1;
                };
                count += row_count;
                worst = @max(worst, row_max);
                if (row_count > 0) {
                    if (band) |*v| {
                        v.left = @min(v.left, left);
                        v.right = @max(v.right, right);
                        v.count += row_count;
                        v.max = @max(v.max, row_max);
                    } else band = .{ .top = y, .left = left, .right = right, .count = row_count, .max = row_max };
                } else if (band) |v| {
                    try out.print("y {d}-{d}  x {d}-{d}  {d} pixels, max {d}\n", .{ v.top, y, v.left, v.right, v.count, v.max });
                    band = null;
                }
            }
            const total = @as(f64, @floatFromInt(a.width)) * @as(f64, @floatFromInt(height));
            try out.print("{d} pixels differ ({d:.3}%), {d} by more than 16, worst {d}, sum {d}\n", .{ count, @as(f64, @floatFromInt(count)) / total * 100, large, worst, sum });
            if (args.len > 4) try write(init, args[4], .init(result, a.width, height));
        },
        .crop, .dump => {
            const x = try std.fmt.parseInt(usize, args[3], 10);
            const y = try std.fmt.parseInt(usize, args[4], 10);
            const w = @min(try std.fmt.parseInt(usize, args[5], 10), a.width - x);
            const h = @min(try std.fmt.parseInt(usize, args[6], 10), a.height - y);
            if (command == .dump) {
                const channel = if (args.len > 7) args[7][0] else 'r';
                const shift: u5 = switch (channel) {
                    'a' => 24,
                    'b' => 0,
                    'g' => 8,
                    else => 16,
                };
                for (y..y + h) |row| {
                    for (a.pixels[row * a.width + x ..][0..w]) |p| try out.print("{d:4}", .{p >> shift & 0xFF});
                    try out.writeByte('\n');
                }
                return;
            }
            const zoom = try std.fmt.parseInt(usize, args[7], 10);
            const pixels = try arena.alloc(u32, w * zoom * h * zoom);
            for (0..h * zoom) |row| for (0..w * zoom) |column| {
                pixels[row * w * zoom + column] = a.pixels[(y + row / zoom) * a.width + x + column / zoom];
            };
            try write(init, args[8], .init(pixels, @intCast(w * zoom), @intCast(h * zoom)));
        },
    }
}

fn distance(a: u32, b: u32) u32 {
    var d: u32 = 0;
    for ([_]u5{ 0, 8, 16 }) |s| d = @max(d, @abs(@as(i32, @intCast(a >> s & 0xFF)) - @as(i32, @intCast(b >> s & 0xFF))));
    return d;
}

fn read(io: Io, arena: std.mem.Allocator, path: []const u8) !png.Bitmap {
    return png.decode(arena, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 20)));
}

fn write(init: std.process.Init, path: []const u8, canvas: Canvas) !void {
    const file = try Io.Dir.cwd().createFile(init.io, path, .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(init.io, &buffer);
    try canvas.writePng(init.arena.allocator(), &writer.interface);
    try writer.interface.flush();
}
