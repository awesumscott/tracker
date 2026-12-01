// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
const std = @import("std");

// trk-gui: a prism front end over the trk store. Its own package so the root
// `zig build` stays std-only. trk comes from `..` (the `tracker`, `trk_cli` and
// `trk_discover` modules); prism is a pinned git dependency.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const trk = b.dependency("trk", .{ .target = target, .optimize = optimize });
    const prism = b.dependency("prism", .{ .target = target, .optimize = optimize });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "tracker", .module = trk.module("tracker") },
            .{ .name = "trk_cli", .module = trk.module("trk_cli") },
            .{ .name = "trk_discover", .module = trk.module("trk_discover") },
            .{ .name = "prism", .module = prism.module("prism") },
            // prism_app carries the user32/gdi32 links for its Windows-native arm.
            .{ .name = "prism_app", .module = prism.module("prism_app") },
        },
    });
    const exe = b.addExecutable(.{ .name = "trk-gui", .root_module = mod });
    // comctl32 v6 + PMv2 DPI awareness (win32.manifest). trk-gui stays a console-subsystem exe: the same
    // binary runs `--mode terminal`.
    if (target.result.os.tag == .windows) mod.addWin32ResourceFile(.{ .file = b.path("win32.rc") });
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run trk-gui's unit tests").dependOn(&b.addRunArtifact(tests).step);
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run trk-gui (pass args after --, e.g. -- --mode native)").dependOn(&run.step);
}
