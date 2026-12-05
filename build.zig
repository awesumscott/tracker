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

    // Build identity for `trk version` (see `gitInfo`): the commit and its
    // commit time, "unknown" when git is unavailable.
    const info = gitInfo(b);
    const opts = b.addOptions();
    opts.addOption([]const u8, "commit", info.commit);
    opts.addOption([]const u8, "committed", info.committed);
    const build_options = opts.createModule();

    // The platform-free library module (importable by a host project's adoption
    // and by the CLI).
    const tracker = b.addModule("tracker", .{
        .root_source_file = b.path("src/tracker.zig"),
        .target = target,
        .optimize = optimize,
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
    //   zig build --prefix ~/.local -Doptimize=ReleaseSafe   -> ~/.local/bin/trk
    //   zig build --prefix C:\Tools -Doptimize=ReleaseSafe   -> C:\Tools\bin\trk.exe
    // If your PATH dir is flat (no trailing `bin`), drop the exe straight in with
    //   zig build --prefix <dir> --prefix-exe-dir . -Doptimize=ReleaseSafe -> <dir>/trk
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the trk CLI (pass args after --)").dependOn(&run.step);

    // `zig build test` runs all unit tests (ulid + model + json_codec + store +
    // the disk-backed integration tests).
    const test_step = b.step("test", "Run tracker unit tests");
    const unit = b.addTest(.{ .root_module = tracker });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // CLI + projection tests (cli_test.zig drives cli.zig). It imports the
    // `tracker` module and cli.zig, so it gets its own test module with that
    // import wired.
    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("src/cli_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "build_options", .module = build_options } },
    });
    const cli_test = b.addTest(.{ .root_module = cli_test_mod });
    test_step.dependOn(&b.addRunArtifact(cli_test).step);

    // MCP server tests (mcp_test.zig drives mcp.zig, which dispatches through
    // cli.zig), wired the same way as cli_test.
    const mcp_test_mod = b.createModule(.{
        .root_source_file = b.path("src/mcp_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "tracker", .module = tracker }, .{ .name = "build_options", .module = build_options } },
    });
    const mcp_test = b.addTest(.{ .root_module = mcp_test_mod });
    test_step.dependOn(&b.addRunArtifact(mcp_test).step);

    // Store-root discovery tests (discover_test.zig drives discover.zig, the
    // module main.zig's findRoot lives in). No `tracker` import needed --
    // discovery is std.Io.Dir-only, no store/CLI dependency.
    const discover_test_mod = b.createModule(.{
        .root_source_file = b.path("src/discover_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    const discover_test = b.addTest(.{ .root_module = discover_test_mod });
    test_step.dependOn(&b.addRunArtifact(discover_test).step);
}

const GitInfo = struct { commit: []const u8, committed: []const u8 };

/// Commit id (12 hex, plus `-dirty` when a BUILD INPUT -- build.zig,
/// build.zig.zon, src/ -- differs from HEAD; tracker data and docs churn on
/// nearly every build and do not change the binary) and COMMIT time (ISO 8601)
/// of the tree being built, via git at configure time.
/// Every failure (no git binary, not a repo, a tarball, or a tree that merely
/// sits inside some OUTER repo) degrades to "unknown"; it never fails the build.
/// The time is the commit's, not the wall clock: a wall-clock stamp would make
/// two builds of one commit differ and change the compiled options on every
/// build, defeating the cache.
///
/// Zig caches build-configuration results; the repo state is not a tracked
/// input, so the cache is poisoned to re-run configure on every build
/// (otherwise the commit and time would go stale between builds).
fn gitInfo(b: *std.Build) GitInfo {
    const unknown: GitInfo = .{ .commit = "unknown", .committed = "unknown" };
    b.graph.poisonCache();
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    // `-C <root>` walks UP into an enclosing repo, so a tarball or `git archive`
    // unpacked inside another checkout would report the outer commit. The
    // build root is the repo's own toplevel iff git's prefix for it is empty.
    const prefix = gitOut(b, &.{ "git", "--no-optional-locks", "-C", root, "rev-parse", "--show-prefix" }) orelse return unknown;
    if (prefix.len != 0) return unknown;
    const sha = gitOut(b, &.{ "git", "--no-optional-locks", "-C", root, "rev-parse", "--short=12", "HEAD" }) orelse return unknown;
    if (sha.len == 0) return unknown;
    // --no-optional-locks: `status` would otherwise refresh .git/index on every
    // `zig build` and could collide with a concurrent add/commit/merge.
    const status = gitOut(b, &.{ "git", "--no-optional-locks", "-C", root, "status", "--porcelain", "--untracked-files=no", "--", "build.zig", "build.zig.zon", "src" });
    const dirty = if (status) |st| st.len != 0 else false;
    const commit = if (dirty) b.fmt("{s}-dirty", .{sha}) else sha;
    const committed = gitOut(b, &.{ "git", "--no-optional-locks", "-C", root, "log", "-1", "--format=%cI" }) orelse "";
    return .{ .commit = commit, .committed = if (committed.len == 0) "unknown" else committed };
}

fn gitOut(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    const out = switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| stdout,
        else => return null,
    };
    return std.mem.trim(u8, out, " \t\r\n");
}
