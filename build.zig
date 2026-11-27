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
    b.step("test", "Run parser tests").dependOn(&b.addRunArtifact(sys_tests).step);
}
