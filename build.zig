// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
const std = @import("std");

// `tracker` — the in-repo issue-tracker host tool (Wave 2: library + store +
// the `trk` CLI + the render/tree projections + host unit tests). Std-only, no
// OS-specific syscalls beyond std.Io, so it cross-compiles cleanly (verified
// with `zig build -Dtarget=x86_64-windows-gnu`).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Build identity for `trk version`: the commit and its commit time, "unknown" when git is
    // unavailable. `tools/gitinfo.zig` (a host exe) prints them as the `build_options` module's source
    // and runs on every build (`has_side_effects`: the repo state is not a tracked input), but the same
    // commit yields the same bytes, so nothing downstream recompiles until the commit changes. Unlike
    // `Graph.poisonCache` this neither reconfigures every run nor poisons the configuration of a
    // consumer of this package (gui/), and it works under `--cache-poison=disallowed`.
    const gitinfo = b.addExecutable(.{
        .name = "gitinfo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gitinfo.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const gitinfo_run = b.addRunArtifact(gitinfo);
    gitinfo_run.setCwd(b.path("."));
    gitinfo_run.has_side_effects = true;
    const build_options = b.createModule(.{
        .root_source_file = gitinfo_run.captureStdOut(.{ .basename = "git_info.zig" }),
    });

    // The platform-free library module (importable by a host project's adoption
    // and by the CLI).
    const tracker = b.addModule("tracker", .{
        .root_source_file = b.path("src/tracker.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Test-only helpers (hermetic git runner, raw-log fixtures) shared by the test files. It
    // imports `tracker`; `tracker` must NOT import it back (the std-only library's graph stays
    // free of test modules). store_test, which runs through tracker.zig's test block, does not use it.
    const test_support = b.createModule(.{
        .root_source_file = b.path("src/test_support.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "tracker", .module = tracker }},
    });

    // The CLI core as a module, for `gui/` (trk-gui), which reads and writes
    // through `Cli.dispatch` exactly as the MCP server does. Nothing here
    // imports it; the exe below compiles cli.zig through main.zig.
    _ = b.addModule("trk_cli", .{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "build_options", .module = build_options } },
    });

    // Store-root discovery, for the same consumer (std-only; cli.zig does not
    // import it, so the two modules share no file).
    _ = b.addModule("trk_discover", .{
        .root_source_file = b.path("src/discover.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The `trk` executable. main.zig is a thin shell over cli.zig (same dir, so
    // `@import("cli.zig")` resolves); cli.zig imports the `tracker` module.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "build_options", .module = build_options } },
    });
    const exe = b.addExecutable(.{ .name = "trk", .root_module = exe_mod });
    // Install trk. Default lands in `zig-out/bin/trk`. To deploy onto your PATH,
    // use Zig's built-in install prefix (cross-platform, picks `trk.exe` on
    // Windows automatically):
    //   zig build --prefix ~/.local -Doptimize=safe   -> ~/.local/bin/trk
    //   zig build --prefix C:\Tools -Doptimize=safe   -> C:\Tools\bin\trk.exe
    // If your PATH dir is flat (no trailing `bin`), drop the exe straight in with
    //   zig build --prefix <dir> --prefix-exe-dir . -Doptimize=safe -> <dir>/trk
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the trk CLI (pass args after --)").dependOn(&run.step);

    // `zig build test` runs all unit tests (ulid + model + json_codec + store +
    // the disk-backed integration tests).
    const test_step = b.step("test", "Run tracker unit tests");
    // `test-compile` builds every test binary without running it, so a foreign target
    // (`-Dtarget=x86_64-windows-gnu`, which `zig build test` cannot run) still type-checks
    // all test code, Windows-only arms included.
    const compile_step = b.step("test-compile", "Compile every test binary without running it");
    const unit = b.addTest(.{ .root_module = tracker });
    test_step.dependOn(&b.addRunArtifact(unit).step);
    _ = unit.getEmittedBin();
    compile_step.dependOn(&unit.step);

    // The shared support module's own tests (the hermetic git runner).
    const support_test = b.addTest(.{ .root_module = test_support });
    test_step.dependOn(&b.addRunArtifact(support_test).step);
    _ = support_test.getEmittedBin();
    compile_step.dependOn(&support_test.step);

    // Store integration tests (store_test.zig). A root of its own, not part of the
    // `tracker` module's test block, because it needs `test_support` and the tracker
    // module must not import that.
    const store_test_mod = b.createModule(.{
        .root_source_file = b.path("src/store_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "test_support", .module = test_support } },
    });
    const store_test = b.addTest(.{ .root_module = store_test_mod });
    test_step.dependOn(&b.addRunArtifact(store_test).step);
    _ = store_test.getEmittedBin();
    compile_step.dependOn(&store_test.step);

    // CLI + projection tests (cli_test.zig drives cli.zig). It imports the
    // `tracker` module and cli.zig, so it gets its own test module with that
    // import wired.
    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("src/cli_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "build_options", .module = build_options }, .{ .name = "test_support", .module = test_support } },
    });
    const cli_test = b.addTest(.{ .root_module = cli_test_mod });
    test_step.dependOn(&b.addRunArtifact(cli_test).step);
    _ = cli_test.getEmittedBin();
    compile_step.dependOn(&cli_test.step);

    // MCP server tests (mcp_test.zig drives mcp.zig, which dispatches through
    // cli.zig), wired the same way as cli_test.
    const mcp_test_mod = b.createModule(.{
        .root_source_file = b.path("src/mcp_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "build_options", .module = build_options }, .{ .name = "test_support", .module = test_support } },
    });
    const mcp_test = b.addTest(.{ .root_module = mcp_test_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_test).step);
    _ = mcp_test.getEmittedBin();
    compile_step.dependOn(&mcp_test.step);

    // Store-root discovery tests (discover_test.zig drives discover.zig, the
    // module main.zig's findRoot lives in). No `tracker` import needed --
    // discovery is std.Io.Dir-only, no store/CLI dependency.
    const discover_test_mod = b.createModule(.{
        .root_source_file = b.path("src/discover_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "test_support", .module = test_support }},
    });
    const discover_test = b.addTest(.{ .root_module = discover_test_mod });
    test_step.dependOn(&b.addRunArtifact(discover_test).step);
    _ = discover_test.getEmittedBin();
    compile_step.dependOn(&discover_test.step);
}
