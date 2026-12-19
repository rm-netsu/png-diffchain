const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const png_dep = b.dependency("png", .{
        .target = target,
        .optimize = optimize,
    });

    const png_diffchain_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{
            .name = "png",
            .module = png_dep.module("png"),
        }},
    });

    const exe = b.addExecutable(.{
        .name = "png-diffchain",
        .root_module = png_diffchain_mod,
    });
    b.installArtifact(exe);

    const unit_tests = b.addTest(.{
        .root_module = png_diffchain_mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
