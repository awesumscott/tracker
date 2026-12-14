// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Store-root discovery tests: the plain git-style walk-up, and the
//! worktree-boundary hardening (a linked worktree's `.git` FILE stops the
//! walk cold — it must never resolve into an enclosing repo's `.tracker`,
//! the 2026-07-22 incident this module exists to close). Disk-backed via
//! `std.testing.tmpDir`, matching store_test.zig's convention.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const discover = @import("discover.zig");

const io = testing.io;

/// Write a small marker file through `dir` (as `findRoot` would resolve a
/// store root, before `Store` ever gets involved), then assert it landed at
/// `expected_rel_path` relative to `tmp_root` and NOWHERE else plausible —
/// pinning down exactly which directory `findRoot` actually resolved to.
fn assertResolvedTo(tmp_root: std.Io.Dir, root: discover.Root, expected_rel_path: []const u8) !void {
    try root.dir.writeFile(io, .{ .sub_path = "PROBE", .data = "x" });
    var buf: [256]u8 = undefined;
    const expected_probe = try std.mem.print(&buf, "{s}/PROBE", .{expected_rel_path});
    try tmp_root.access(io, expected_probe, .{});
}

test "findRoot: .tracker at start itself (depth 0) is used directly, unowned" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");

    const root = try discover.findRoot(testing.allocator, io, tmp.dir);
    defer if (root.owned) root.dir.close(io);

    try testing.expect(!root.owned);
    try assertResolvedTo(tmp.dir, root, ".");
}

test "findRoot: walks up several levels to find .tracker, ancestor is owned" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");
    try tmp.dir.createDirPath(io, "a/b/c");
    var start = try tmp.dir.openDir(io, "a/b/c", .{});
    defer start.close(io);

    const root = try discover.findRoot(testing.allocator, io, start);
    defer if (root.owned) root.dir.close(io);

    try testing.expect(root.owned);
    try assertResolvedTo(tmp.dir, root, ".");
}

// Note: a "no .tracker and no worktree boundary ANYWHERE up to the filesystem root"
// case can't be tested deterministically against `testing.tmpDir` -- it roots
// under the real process cwd (this repo, `~/dev/zig/trk`, which walking
// up would legitimately reach and find ITS OWN dev `.tracker` a few levels
// above `.zig-cache/tmp/<rand>/` -- correctly, since that's the exact
// "runs from any subdirectory of a project" behavior for a plain,
// non-worktree tree). The case below instead pins the depth-0 branch of the
// same fallback: a boundary hit with nothing there returns itself, unowned,
// rather than climbing further (whatever real ancestry sits above it).
test "findRoot: a worktree root with no .tracker of its own, queried directly, uses itself -- unowned, no climb" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: /fake/main/.git/worktrees/x\n" });

    const root = try discover.findRoot(testing.allocator, io, tmp.dir);
    defer if (root.owned) root.dir.close(io);

    try testing.expect(!root.owned);
    try assertResolvedTo(tmp.dir, root, ".");
}

test "findRoot: a linked worktree's .git FILE stops the walk even without its own .tracker -- never escapes to the enclosing repo's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The "main repo": has its own live .tracker.
    try tmp.dir.createDirPath(io, ".tracker");
    // The "worktree": a `.git` FILE (the linked-worktree marker), no .tracker
    // of its own -- e.g. a stale worktree, or a `.claude/worktrees/<id>/`
    // scratch dir predating .tracker's introduction. `sub` is a deeper dir an
    // agent might actually be cd'd into.
    try tmp.dir.createDirPath(io, "worktree/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "worktree/.git", .data = "gitdir: /fake/main/.git/worktrees/x\n" });
    var start = try tmp.dir.openDir(io, "worktree/sub", .{});
    defer start.close(io);

    const root = try discover.findRoot(testing.allocator, io, start);
    defer if (root.owned) root.dir.close(io);

    // Must resolve to the worktree root (isolated), never `.` (the main
    // repo's live .tracker) -- that escape is exactly the incident.
    try testing.expect(root.owned);
    try assertResolvedTo(tmp.dir, root, "worktree");
}

test "findRoot: a worktree WITH its own .tracker uses it directly, never the enclosing repo's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker"); // main repo's (must be ignored)
    try tmp.dir.createDirPath(io, "worktree/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "worktree/.git", .data = "gitdir: /fake/main/.git/worktrees/x\n" });
    try tmp.dir.createDirPath(io, "worktree/.tracker"); // the worktree's own, isolated copy
    var start = try tmp.dir.openDir(io, "worktree/sub", .{});
    defer start.close(io);

    const root = try discover.findRoot(testing.allocator, io, start);
    defer if (root.owned) root.dir.close(io);

    try testing.expect(root.owned);
    try assertResolvedTo(tmp.dir, root, "worktree");
}

test "findRoot: a plain (non-worktree) .git DIRECTORY is not a boundary -- walk continues past it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker"); // enclosing ancestor's
    try tmp.dir.createDirPath(io, "repo/.git"); // ordinary repo root: .git is a DIRECTORY
    try tmp.dir.createDirPath(io, "repo/sub");
    var start = try tmp.dir.openDir(io, "repo/sub", .{});
    defer start.close(io);

    const root = try discover.findRoot(testing.allocator, io, start);
    defer if (root.owned) root.dir.close(io);

    // No boundary here (a plain repo root doesn't stop the walk, only a
    // linked-worktree/submodule .git FILE does) -- so it finds the ancestor
    // .tracker, same as pre-fix behavior for a non-worktree tree.
    try testing.expect(root.owned);
    try assertResolvedTo(tmp.dir, root, ".");
}

fn absOf(dir: std.Io.Dir, sub: []const u8) ![]u8 {
    const z = try dir.realPathFileAlloc(io, sub, testing.allocator);
    defer testing.allocator.free(z);
    return testing.allocator.dupe(u8, z);
}

test "Trees.init: a .git file whose gitdir is gone is a stale worktree, refused -- never a submodule" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "wt");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: ../gone/.git/worktrees/wt\n" });
    const wt = try absOf(tmp.dir, "wt");
    defer testing.allocator.free(wt);

    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    try testing.expectError(error.Refused, discover.Trees.init(testing.allocator, io, wt, &msg));
    try testing.expect(std.mem.find(u8, msg.items, "stale .git file: gitdir ") != null);
    try testing.expect(std.mem.find(u8, msg.items, "does not exist") != null);
}

test "Trees.init: a .git file to an existing gitdir with no commondir is a submodule, its own main" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "super/.git/modules/sub");
    try tmp.dir.createDirPath(io, "super/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "super/sub/.git", .data = "gitdir: ../.git/modules/sub\n" });
    const sub = try absOf(tmp.dir, "super/sub");
    defer testing.allocator.free(sub);
    const modules = try absOf(tmp.dir, "super/.git/modules/sub");
    defer testing.allocator.free(modules);

    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    var t = try discover.Trees.init(testing.allocator, io, sub, &msg);
    defer t.deinit();
    try testing.expectEqualStrings(sub, t.main_root.?);
    try testing.expectEqualStrings(modules, t.common_dir.?); // realPath'd
}

test "Trees.init: an unparseable or unreadable .git is a refusal message, not a Zig error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "nogitdir");
    try tmp.dir.writeFile(io, .{ .sub_path = "nogitdir/.git", .data = "garbage\n" });
    const a = try absOf(tmp.dir, "nogitdir");
    defer testing.allocator.free(a);
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    try testing.expectError(error.Refused, discover.Trees.init(testing.allocator, io, a, &msg));
    try testing.expect(std.mem.find(u8, msg.items, "no `gitdir:` line") != null);
}

test "a .git symlink is followed by both walks: to a directory it is a repo root, to a file a boundary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/.git");
    try tmp.dir.createDirPath(io, "link");
    tmp.dir.symLink(io, "../real/.git", "link/.git", .{ .is_directory = true }) catch |e| switch (e) {
        // Windows: creating a symlink needs SeCreateSymbolicLinkPrivilege
        // (Developer Mode or an elevated shell).
        error.AccessDenied, error.PermissionDenied => if (builtin.os.tag == .windows) return error.SkipZigTest else return e,
        else => return e,
    };
    const link = try absOf(tmp.dir, "link");
    defer testing.allocator.free(link);
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    var t = try discover.Trees.init(testing.allocator, io, link, &msg);
    defer t.deinit();
    try testing.expectEqualStrings(link, t.main_root.?); // `link` is the root, not an ancestor
    try testing.expect(t.common_dir != null);

    // findRoot: a dir-symlink .git is no boundary, so the enclosing .tracker is found...
    try tmp.dir.createDirPath(io, ".tracker");
    var start = try tmp.dir.openDir(io, "link", .{});
    defer start.close(io);
    const r1 = try discover.findRoot(testing.allocator, io, start);
    defer if (r1.owned) r1.dir.close(io);
    try assertResolvedTo(tmp.dir, r1, ".");

    // ...and a file-symlink .git is a boundary, exactly like the plain file.
    try tmp.dir.createDirPath(io, "wt2/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt2/real-dotgit", .data = "gitdir: /fake/x\n" });
    try tmp.dir.symLink(io, "real-dotgit", "wt2/.git", .{});
    var start2 = try tmp.dir.openDir(io, "wt2/sub", .{});
    defer start2.close(io);
    const r2 = try discover.findRoot(testing.allocator, io, start2);
    defer if (r2.owned) r2.dir.close(io);
    try assertResolvedTo(tmp.dir, r2, "wt2");
}

test "findRoot: no depth cap -- a .tracker 30 levels up is found, never a fallback to the cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");
    const deep = "d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d";
    try tmp.dir.createDirPath(io, deep);
    var start = try tmp.dir.openDir(io, deep, .{});
    defer start.close(io);
    const root = try discover.findRoot(testing.allocator, io, start);
    defer if (root.owned) root.dir.close(io);
    try testing.expect(root.owned);
    try assertResolvedTo(tmp.dir, root, ".");
}
