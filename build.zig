const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
    });
    mod.linkSystemLibrary("sqlite3", .{});
    mod.addCSourceFile(.{ .file = b.path("src/regex.c") });
    // For the encrypted connections of the web server.
    mod.linkSystemLibrary("ssl", .{});
    mod.linkSystemLibrary("crypto", .{});
    mod.linkSystemLibrary("qrencode", .{});

    if (target.result.os.tag == .macos) {
        mod.addCSourceFile(.{ .file = b.path("src/macos/camera.m"), .flags = &.{"-fobjc-arc"} });
        for ([_][]const u8{ "Foundation", "AVFoundation", "CoreMedia", "CoreVideo", "Vision" }) |framework|
            mod.linkFramework(framework, .{});
    }

    const exe = b.addExecutable(.{ .name = "aim", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the TUI").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
