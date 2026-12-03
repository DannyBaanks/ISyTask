const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const libs = [_][]const u8{ "gtk4", "libadwaita-1", "x11", "gio-unix-2.0" };

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    for (libs) |l| tc.linkSystemLibrary(l, .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    });
    for (libs) |l| mod.linkSystemLibrary(l, .{});

    const exe = b.addExecutable(.{ .name = "isytask", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run isytask").dependOn(&run.step);

    // Headless, read-only process metrics (no GUI): same Sampler, one JSON document per run.
    // Links only libc + X11 (the Sampler's X11 code is compiled in but never opened headless).
    const metrics = b.addExecutable(.{ .name = "isytask-metrics", .root_module = b.createModule(.{
        .root_source_file = b.path("src/metrics.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    }) });
    metrics.root_module.linkSystemLibrary("x11", .{});
    b.installArtifact(metrics);

    const vt = b.addExecutable(.{ .name = "vtest", .root_module = b.createModule(.{
        .root_source_file = b.path("src/vtest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    }) });
    for (libs) |l| vt.root_module.linkSystemLibrary(l, .{});
    b.step("vtest", "varargs probe").dependOn(&b.addRunArtifact(vt).step);

    // Pure parsers (no GTK) are unit-tested on their own.
    const sys_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/parse.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const core_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/metrics_core.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const test_step = b.step("test", "Run parser and metrics-core tests");
    test_step.dependOn(&b.addRunArtifact(sys_tests).step);
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
}
