// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Test-only helpers shared by store_test, cli_test, mcp_test and discover_test:
//! a hermetic git runner and the raw-log fixtures. Wired as the `test_support`
//! module in build.zig; nothing outside tests imports it.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const tracker = @import("tracker");

const io = testing.io;

/// Variables that redirect git to a repository other than the one under `dir`.
const redirecting_vars = [_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY" };

/// Run `argv` (argv[0] is `git`) in `dir` with a hermetic environment: the parent's
/// repository-redirecting variables dropped, no global or system config, no signing, no hooks.
/// Fails with `error.GitCommandFailed` on a non-zero exit; a missing git skips the test.
pub fn runGit(gpa: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8) !void {
    var parent = try testing.environ.createMap(gpa);
    defer parent.deinit();
    return runGitEnv(gpa, dir, argv, &parent);
}

/// `runGit` over an explicit parent environment (the seam the hermeticity test drives).
pub fn runGitEnv(gpa: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8, parent: *const std.process.Environ.Map) !void {
    var env = try parent.clone(gpa);
    defer env.deinit();
    for (redirecting_vars) |k| _ = env.swapRemove(k);
    try env.put("GIT_CONFIG_GLOBAL", if (builtin.os.tag == .windows) "NUL" else "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.append(gpa, argv[0]);
    try full.appendSlice(gpa, &.{ "-c", "commit.gpgsign=false", "-c", "core.hooksPath=" });
    try full.appendSlice(gpa, argv[1..]);

    const r = std.process.run(gpa, io, .{ .argv = full.items, .cwd = .{ .dir = dir }, .environ_map = &env }) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    };
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return error.GitCommandFailed;
}

/// `git init` plus the identity a commit needs.
pub fn gitInit(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
    try runGit(gpa, dir, &.{ "git", "init", "-q" });
    try runGit(gpa, dir, &.{ "git", "config", "user.email", "trk-test@example.com" });
    try runGit(gpa, dir, &.{ "git", "config", "user.name", "trk test" });
}

/// Stage `.tracker/log.jsonl` and commit it with `msg`.
pub fn gitCommitLog(gpa: std.mem.Allocator, dir: std.Io.Dir, msg: []const u8) !void {
    try runGit(gpa, dir, &.{ "git", "add", ".tracker/log.jsonl" });
    try runGit(gpa, dir, &.{ "git", "commit", "-q", "-m", msg });
}

/// True when `flag` occurs in `text` as a whole token: not glued to a neighbouring flag
/// character, so `--tag` is not found inside `--tags` or `x--tag`.
pub fn hasFlagToken(text: []const u8, flag: []const u8) bool {
    var from: usize = 0;
    while (std.mem.find(u8, text[from..], flag)) |off| {
        const at = from + off;
        const end = at + flag.len;
        const before_ok = at == 0 or !isFlagChar(text[at - 1]);
        const after_ok = end == text.len or !isFlagChar(text[end]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

fn isFlagChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

test "hasFlagToken: whole tokens only" {
    try testing.expect(hasFlagToken("use --tag <t>", "--tag"));
    try testing.expect(hasFlagToken("[--tag=x]", "--tag"));
    try testing.expect(hasFlagToken("--tag", "--tag"));
    try testing.expect(!hasFlagToken("--tags and --not-tag", "--tag"));
    try testing.expect(!hasFlagToken("x--tag", "--tag"));
    try testing.expect(hasFlagToken("--tags and --tag.", "--tag"));
}

/// A distinct, time-ordered id: `base_ms + i`.
pub fn mintId(base_ms: u48, i: u48) tracker.Ulid {
    return tracker.ulid.mintAt(io, base_ms + i);
}

/// Encode `events` verbatim, in the given order, as `.tracker/<name>` (default dir created).
pub fn writeRawFile(dir: std.Io.Dir, name: []const u8, events: []const tracker.Event) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (events) |ev| {
        try tracker.json_codec.encode(&buf, testing.allocator, ev);
        try buf.append(testing.allocator, '\n');
    }
    try writeBytes(dir, name, buf.items);
}

/// `.tracker/log.jsonl` as bytes; the caller frees with `testing.allocator`.
pub fn logBytes(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, ".tracker/log.jsonl", testing.allocator, .unlimited);
}

/// `.tracker/log.jsonl` as `s` reads it: through its open session's handle
/// when it holds one. Use this, not `logBytes`, while any Store holds the log's
/// exclusive lock: a Windows byte-range lock is mandatory, so a second handle's
/// read of byte 0 fails with LockViolation. `s` must allocate with
/// `testing.allocator` (as `loaded` does); the caller frees with it.
pub fn sessionLogBytes(s: *tracker.Store) ![]u8 {
    const both = try s.readStoreBytes();
    if (both.snap) |b| s.gpa.free(b);
    return both.log orelse try testing.allocator.dupe(u8, "");
}

/// Write `bytes` verbatim as `.tracker/<name>` (default dir created).
pub fn writeBytes(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var sub = try dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = name, .data = bytes });
}

/// Length of `.tracker/log.jsonl` in bytes.
pub fn logLen(dir: std.Io.Dir) !usize {
    const bytes = try logBytes(dir);
    defer testing.allocator.free(bytes);
    return bytes.len;
}

/// Append one encoded event line to `.tracker/log.jsonl` without any Store (a hand-written
/// line, a union-merge arrival, an old binary's write).
pub fn appendRaw(dir: std.Io.Dir, ev: tracker.Event) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try tracker.json_codec.encode(&buf, testing.allocator, ev);
    try buf.append(testing.allocator, '\n');
    try appendRawBytes(dir, buf.items);
}

/// Append one `add` per id (title "t") through a Store.
pub fn seedTasks(dir: std.Io.Dir, ids: []const tracker.Ulid) !void {
    var s = tracker.Store.open(testing.allocator, io, dir);
    defer s.deinit();
    try s.load();
    for (ids) |id| try s.append(.{ .add = .{ .id = id, .title = "t" } });
}

/// Open and load a Store over `dir`; the caller deinits.
pub fn loaded(dir: std.Io.Dir) !tracker.Store {
    var s = tracker.Store.open(testing.allocator, io, dir);
    errdefer s.deinit();
    try s.load();
    return s;
}

/// Append raw bytes to `.tracker/log.jsonl` without any Store.
pub fn appendRawBytes(dir: std.Io.Dir, extra: []const u8) !void {
    const old = try logBytes(dir);
    defer testing.allocator.free(old);
    const all = try std.mem.concat(testing.allocator, u8, &.{ old, extra });
    defer testing.allocator.free(all);
    try writeBytes(dir, "log.jsonl", all);
}

test "runGit: a parent GIT_DIR pointing nowhere does not redirect init" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent = try testing.environ.createMap(testing.allocator);
    defer parent.deinit();
    try parent.put("GIT_DIR", "/nonexistent/trk-bogus-git-dir");
    try parent.put("GIT_WORK_TREE", "/nonexistent/trk-bogus-work-tree");
    try runGitEnv(testing.allocator, tmp.dir, &.{ "git", "init", "-q" }, &parent);
    try tmp.dir.access(io, ".git", .{});
}
