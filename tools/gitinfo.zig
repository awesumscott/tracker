// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Build-time helper (host-only, run by build.zig): prints the build identity `trk version` reports
//! as a Zig source file on stdout, used as the `build_options` module.
//!
//!     pub const commit = "<12 hex>[-dirty]";   // "unknown" when git cannot say
//!     pub const committed = "<ISO 8601 commit time>";
//!
//! Run with the package root as cwd. The commit is dirty when a BUILD INPUT (build.zig, build.zig.zon,
//! src/) differs from HEAD; tracker data and docs churn on nearly every build and do not change the
//! binary. The time is the commit's, not the wall clock, so one commit always yields identical bytes
//! and an unchanged tree recompiles nothing.
//!
//! Every failure (no git binary, not a repo, a tarball, or a tree that merely sits inside some OUTER
//! repo) degrades to "unknown"; it never fails the build. The cwd must itself hold a `.git` entry (a
//! directory, or the file a linked worktree has): `git -C` would otherwise walk UP into an enclosing
//! checkout and report ITS commit for a package unpacked inside another repo.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator(); // process-lifetime: nothing to free, nothing to leak-report
    const io = init.io;
    var commit: []const u8 = "unknown";
    var committed: []const u8 = "unknown";
    if (identity(arena, io)) |info| {
        commit = info.commit;
        committed = info.committed;
    }
    const out = try std.fmt.allocPrint(arena, "pub const commit = \"{s}\";\npub const committed = \"{s}\";\n", .{ commit, committed });
    try std.Io.File.stdout().writeStreamingAll(io, out);
}

const Info = struct { commit: []const u8, committed: []const u8 };

fn identity(arena: std.mem.Allocator, io: std.Io) ?Info {
    std.Io.Dir.cwd().access(io, ".git", .{}) catch return null;
    const sha = git(arena, io, &.{ "rev-parse", "--short=12", "HEAD" }) orelse return null;
    if (sha.len == 0 or !plain(sha)) return null;
    // --no-optional-locks (in `git`): `status` would otherwise refresh .git/index on every build and
    // could collide with a concurrent add/commit/merge.
    const status = git(arena, io, &.{ "status", "--porcelain", "--untracked-files=no", "--", "build.zig", "build.zig.zon", "src" });
    const dirty = if (status) |st| st.len != 0 else false;
    const commit = if (dirty) std.fmt.allocPrint(arena, "{s}-dirty", .{sha}) catch return null else sha;
    const time = git(arena, io, &.{ "log", "-1", "--format=%cI" }) orelse "";
    return .{ .commit = commit, .committed = if (time.len != 0 and plain(time)) time else "unknown" };
}

/// What may sit inside a string literal below: hex, digits and the ISO-8601 punctuation. Nothing needs escaping.
fn plain(s: []const u8) bool {
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '-', ':', '+', '.' => {},
        else => return false,
    };
    return true;
}

fn git(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) ?[]const u8 {
    const argv = std.mem.concat(arena, []const u8, &.{ &.{ "git", "--no-optional-locks" }, args }) catch return null;
    const res = std.process.run(arena, io, .{ .argv = argv }) catch return null;
    switch (res.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return std.mem.trim(u8, res.stdout, " \t\r\n");
}
