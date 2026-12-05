// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Store-root discovery: walk up from a starting directory looking for
//! `.tracker/`, git-style — with one hard boundary plain git discovery
//! doesn't need: a **linked git worktree's root**. A linked worktree's `.git`
//! is a plain FILE (`gitdir: <path/to/main/.git/worktrees/<id>>`), never a
//! directory — that's the on-disk marker `git worktree add` leaves, readable
//! with no git binary. The walk must never continue PAST that marker into the
//! enclosing repo, even when the worktree's own `.tracker` is missing (a
//! stale worktree, one checked out from a commit predating `.tracker`, or a
//! `.claude/worktrees/<id>/` scratch dir that isn't a real git worktree at
//! all and so never gets its own `.git`/`.tracker` — that last case is the
//! one that bit us: see docs/design.md's disjoint-writer section). Left
//! unbounded, a mutation issued from inside such a directory resolves to the
//! orchestrator's LIVE `.tracker/log.jsonl`, not an isolated copy — a
//! "revert" run there stomped a concurrent write in production
//! (2026-07-22).
//!
//! A plain (non-worktree) git submodule also marks its root with a `.git`
//! FILE, so the same boundary correctly stops there too — not just the
//! worktree case this was built for.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// A located store root + whether we opened it (and so must close it). The
/// starting dir itself is borrowed (no close); an opened ancestor must be
/// closed by the caller.
pub const Root = struct { dir: Io.Dir, owned: bool };

/// Walk up from `start` looking for a `.tracker/` dir. Returns:
///   1. the first ancestor that has `.tracker` (existing git-style discovery), or
///   2. the first linked-worktree-root boundary hit (`.git` present as a
///      FILE) if `.tracker` was never found before it — so a first-run
///      `trk add` there creates an ISOLATED `.tracker`, never one in the
///      enclosing repo, or
///   3. `start` itself, if neither is found within `max_depth` (the prior
///      fallback: a first-run `trk add` outside any worktree/repo still
///      creates `.tracker` under `start`).
pub fn findRoot(io: Io, start: Io.Dir) Root {
    const max_depth = 24; // a repo nests far shallower than this
    var buf: [3 * max_depth + 8]u8 = undefined;
    var depth: usize = 0;
    while (depth <= max_depth) : (depth += 1) {
        var len: usize = 0;
        for (0..depth) |_| {
            @memcpy(buf[len..][0..3], "../");
            len += 3;
        }
        const prefix_len = len;

        @memcpy(buf[len..][0..8], ".tracker");
        const tracker_probe = buf[0 .. len + 8];
        found: {
            start.access(io, tracker_probe, .{}) catch break :found; // not here — check the worktree boundary, then go up
            if (depth == 0) return .{ .dir = start, .owned = false };
            const opened = start.openDir(io, buf[0 .. prefix_len - 1], .{}) catch return .{ .dir = start, .owned = false };
            return .{ .dir = opened, .owned = true };
        }

        // No `.tracker` at this level. If this level IS a linked worktree
        // root (`.git` present and a plain FILE, not a directory), this is a
        // hard boundary: stop here, never walk past it into the enclosing
        // repo — even though it has no `.tracker` of its own yet.
        @memcpy(buf[prefix_len..][0..4], ".git");
        const git_probe = buf[0 .. prefix_len + 4];
        const git_stat = start.statFile(io, git_probe, .{ .follow_symlinks = false }) catch null;
        if (git_stat) |st| {
            if (st.kind == .file) {
                if (depth == 0) return .{ .dir = start, .owned = false };
                const opened = start.openDir(io, buf[0 .. prefix_len - 1], .{}) catch return .{ .dir = start, .owned = false };
                return .{ .dir = opened, .owned = true };
            }
        }
    }
    return .{ .dir = start, .owned = false };
}

/// Which checkouts of one repository exist, found from the filesystem alone
/// (a `.git` directory, or a linked worktree's `.git` FILE -> `commondir`; no
/// git binary). The ONE tree resolver: the MCP server's `tree` argument and
/// the CLI's global `--tree` both call `resolve`, so they cannot drift.
pub const Trees = struct {
    gpa: Allocator,
    io: Io,
    /// The "main" tree: the main checkout's root, or the start dir outside git.
    /// Null for a bare repository (no main checkout exists).
    main_root: ?[]const u8,
    /// The repository's common git dir (real path), or null outside git.
    common_dir: ?[]const u8,

    /// Locate the repository enclosing `start` (an absolute path).
    pub fn init(gpa: Allocator, io: Io, start: []const u8) !Trees {
        var self: Trees = .{ .gpa = gpa, .io = io, .main_root = null, .common_dir = null };
        errdefer self.deinit();

        var dir: []const u8 = start;
        while (true) {
            const dotgit = try std.Io.Dir.path.join(gpa, &.{ dir, ".git" });
            defer gpa.free(dotgit);
            if (Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .directory) {
                    self.common_dir = try realPath(gpa, io, dotgit);
                    self.main_root = try realPath(gpa, io, dir);
                    return self;
                }
                const gitdir = try readGitdirFile(gpa, io, dotgit, dir);
                defer gpa.free(gitdir);
                const commondir_file = try std.Io.Dir.path.join(gpa, &.{ gitdir, "commondir" });
                defer gpa.free(commondir_file);
                const rel = readTrimmed(gpa, io, commondir_file) catch |e| switch (e) {
                    // No `commondir`: not a linked worktree (a submodule's
                    // `.git` file) — this dir is its own main checkout.
                    error.FileNotFound => {
                        self.common_dir = try gpa.dupe(u8, gitdir);
                        self.main_root = try realPath(gpa, io, dir);
                        return self;
                    },
                    else => return e,
                };
                defer gpa.free(rel);
                const common = try std.Io.Dir.path.resolveAlloc(gpa, &.{ gitdir, rel });
                defer gpa.free(common);
                self.common_dir = try realPath(gpa, io, common);
                if (std.mem.eql(u8, std.Io.Dir.path.basename(self.common_dir.?), ".git"))
                    self.main_root = try gpa.dupe(u8, std.Io.Dir.path.dirname(self.common_dir.?).?);
                return self;
            } else |_| {}
            dir = std.Io.Dir.path.dirname(dir) orelse break;
        }
        // Not in a git repository: the start dir is "main", and no other tree exists.
        self.main_root = try realPath(gpa, io, start);
        return self;
    }
    pub fn deinit(self: *Trees) void {
        if (self.main_root) |p| self.gpa.free(p);
        if (self.common_dir) |p| self.gpa.free(p);
        self.* = undefined;
    }

    /// The absolute root of `tree` ("main", or a path naming the main checkout or one
    /// of this repository's registered linked worktrees), or `error.Refused` with
    /// the reason in `msg`. A relative path is taken relative to `base`: the MCP
    /// server passes the main checkout (its documented behaviour), the CLI the cwd.
    pub fn resolve(self: *const Trees, arena: Allocator, tree: []const u8, base: []const u8, msg: *std.ArrayList(u8)) error{ Refused, OutOfMemory }![]const u8 {
        const io = self.io;
        if (std.mem.eql(u8, tree, "main")) {
            return self.main_root orelse refuse(arena, msg, "the main checkout can't be located without git (a bare repository or a separate git dir)", .{});
        }
        const common = self.common_dir orelse
            return refuse(arena, msg, "tree '{s}' refused: this is not inside a git repository, so \"main\" is the only tree", .{tree});

        const joined = try std.Io.Dir.path.resolveAlloc(arena, &.{ base, tree });
        const p = realPath(arena, io, joined) catch
            return refuse(arena, msg, "tree '{s}' refused: no such directory", .{tree});
        if (self.main_root) |m| if (std.mem.eql(u8, p, m)) return m;

        const not_worktree = "tree '{s}' refused: not \"main\" and not a linked worktree of this repository ({s})";
        const dotgit = try std.Io.Dir.path.join(arena, &.{ p, ".git" });
        const st = Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = false }) catch
            return refuse(arena, msg, not_worktree, .{ tree, "it has no .git" });
        if (st.kind != .file)
            return refuse(arena, msg, not_worktree, .{ tree, "its .git is a directory — a separate repository" });
        const gitdir = readGitdirFile(arena, io, dotgit, p) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its .git file names no gitdir" });
        const gitdir_real = realPath(arena, io, gitdir) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir does not exist" });
        const worktrees = try std.Io.Dir.path.join(arena, &.{ common, "worktrees" });
        if (!std.mem.eql(u8, std.Io.Dir.path.dirname(gitdir_real) orelse "", worktrees))
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir belongs to a different repository" });

        // The registration must point back at this very tree.
        const back_file = try std.Io.Dir.path.join(arena, &.{ gitdir_real, "gitdir" });
        const back = readTrimmed(arena, io, back_file) catch
            return refuse(arena, msg, not_worktree, .{ tree, "the repository has no registration for it" });
        const back_abs = try std.Io.Dir.path.resolveAlloc(arena, &.{ gitdir_real, back });
        const back_real = realPath(arena, io, back_abs) catch
            return refuse(arena, msg, not_worktree, .{ tree, "the repository's registration points at a missing path" });
        const dotgit_real = realPath(arena, io, dotgit) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its .git could not be resolved" });
        if (!std.mem.eql(u8, back_real, dotgit_real))
            return refuse(arena, msg, not_worktree, .{ tree, "the repository registers that worktree at a different path" });
        return p;
    }

    fn refuse(arena: Allocator, msg: *std.ArrayList(u8), comptime fmt: []const u8, a: anytype) error{ Refused, OutOfMemory } {
        msg.print(arena, "trk: " ++ fmt ++ "\n", a) catch return error.OutOfMemory;
        return error.Refused;
    }
};

/// `gitdir: <path>` from a `.git` file, resolved against `base`. Caller frees.
fn readGitdirFile(gpa: Allocator, io: Io, path: []const u8, base: []const u8) ![]u8 {
    const content = try readTrimmed(gpa, io, path);
    defer gpa.free(content);
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, content, prefix)) return error.NotAGitdirFile;
    const rel = std.mem.trim(u8, content[prefix.len..], " \t");
    return std.Io.Dir.path.resolveAlloc(gpa, &.{ base, rel });
}

fn readTrimmed(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(bytes);
    return gpa.dupe(u8, std.mem.trim(u8, bytes, " \t\r\n"));
}

fn realPath(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Io.Dir.realPathFileAbsoluteAlloc(io, path, gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}
