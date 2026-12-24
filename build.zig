const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "browser", .root_module = mod });
    b.installArtifact(exe);

    const pixels = b.addExecutable(.{ .name = "pixels", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/pixels.zig"),
        .target = target,
        .optimize = .fast,
        .imports = &.{.{ .name = "browser", .module = b.createModule(.{ .root_source_file = b.path("src/pixels.zig"), .target = target, .optimize = .fast }) }},
    }) });
    b.step("pixels", "Build the screenshot comparison tool").dependOn(&b.addInstallArtifact(pixels, .{}).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the browser").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
