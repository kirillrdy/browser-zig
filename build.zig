const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const jit = b.option(bool, "jit", "Compile hot JavaScript to machine code on x86-64 Linux (default: true)") orelse true;

    const mod = b.createModule(.{
        .root_source_file = if (jit) b.path("src/main.zig") else withoutJit(b),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .macos) {
        mod.link_libc = true;
        for ([_][]const u8{ "AppKit", "QuartzCore", "IOSurface", "CoreGraphics", "CoreFoundation" }) |name| mod.linkFramework(name, .{});
    }

    const exe = b.addExecutable(.{ .name = "browser", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the browser").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

fn withoutJit(b: *std.Build) std.Build.LazyPath {
    const files = b.addWriteFiles();
    const src = files.addCopyDirectory(b.path("src"), "src", .{ .exclude_extensions = &.{"jit/enabled.zig"} });
    _ = files.add("src/js/jit/enabled.zig", "pub const enabled = false;\n");
    return src.path(b, "main.zig");
}
