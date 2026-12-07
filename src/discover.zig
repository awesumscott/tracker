// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Store-root discovery: walk up from a starting directory looking for
//! `.tracker/`, git-style — with one hard boundary plain git discovery
//! doesn't need: a **linked git worktree's root**. A linked worktree's `.git`
//! is a plain FILE (`gitdir: <path/to/main/.git/worktrees/<id>>`), never a
//! directory — that's the on-disk marker `git worktree add` leaves, readable
//! with no git binary. The walk must never continue PAST that marker into the
//! enclosing repo, even when the worktree's own `.tracker` is missing (a
//! stale worktree, or one checked out from a commit predating `.tracker`).
//! Left unbounded, a mutation issued from inside such a directory resolves to
//! the orchestrator's LIVE `.tracker/log.jsonl`, not an isolated copy — a
//! "revert" run there stomped a concurrent write in production (2026-07-22).
//! A `.claude/worktrees/<id>/` scratch dir that is NOT a real git worktree has
//! no `.git` at all, so there is no marker to stop at and the walk does climb
//! into whatever `.tracker` sits above it; `TRK_READONLY=1` is the fix for
//! that case, not this boundary.
//!
//! A `.git` that is a symlink is followed, as git does, in both walks
//! (`findRoot` and `Trees.init`): a link to a directory is an ordinary repo
//! root, a link to a file is a linked-worktree/submodule marker.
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

/// Walk up from `start` looking for a `.tracker/` dir, by path, to the
/// filesystem root (no depth cap). Returns:
///   1. the first ancestor that has `.tracker` (existing git-style discovery), or
///   2. the first linked-worktree-root boundary hit (`.git` present as a
///      FILE, symlinks followed) if `.tracker` was never found before it — so
///      a first-run `trk add` there creates an ISOLATED `.tracker`, never one
///      in the enclosing repo, or
///   3. `start` itself, when neither exists anywhere up to the filesystem root
///      (a first-run `trk init` outside any repo creates `.tracker` there).
/// An ancestor that was found but cannot be opened is an error, never a
/// fallback to `start`: that would make the first write mint a second store.
pub fn findRoot(gpa: Allocator, io: Io, start: Io.Dir) !Root {
    const abs = try start.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(abs);
    const cwd = Io.Dir.cwd();
    var dir: []const u8 = abs;
    while (true) {
        const tracker_probe = try Io.Dir.path.join(gpa, &.{ dir, ".tracker" });
        defer gpa.free(tracker_probe);
        const here = if (cwd.access(io, tracker_probe, .{})) |_| true else |_| false;

        // No `.tracker` at this level. If this level IS a linked worktree
        // root (`.git` present and a plain FILE, not a directory), this is a
        // hard boundary: stop here, never walk past it into the enclosing
        // repo — even though it has no `.tracker` of its own yet.
        var boundary = false;
        if (!here) {
            const git_probe = try Io.Dir.path.join(gpa, &.{ dir, ".git" });
            defer gpa.free(git_probe);
            if (cwd.statFile(io, git_probe, .{})) |st| {
                boundary = st.kind == .file;
            } else |_| {}
        }
        if (here or boundary) {
            if (dir.len == abs.len) return .{ .dir = start, .owned = false };
            return .{ .dir = try cwd.openDir(io, dir, .{}), .owned = true };
        }
        dir = Io.Dir.path.dirname(dir) orelse return .{ .dir = start, .owned = false };
    }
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

    /// Locate the repository enclosing `start` (an absolute path). A `.git`
    /// that cannot be understood (no `gitdir:` line, unreadable, naming a
    /// gitdir that no longer exists) is `error.Refused` with the reason in
    /// `msg` (allocated with `gpa`); symlinks are followed, as `findRoot` does.
    pub fn init(gpa: Allocator, io: Io, start: []const u8, msg: *std.ArrayList(u8)) error{ Refused, OutOfMemory }!Trees {
        var self: Trees = .{ .gpa = gpa, .io = io, .main_root = null, .common_dir = null };
        errdefer self.deinit();

        var dir: []const u8 = start;
        while (true) {
            const dotgit = try Io.Dir.path.join(gpa, &.{ dir, ".git" });
            defer gpa.free(dotgit);
            if (Io.Dir.cwd().statFile(io, dotgit, .{})) |st| {
                if (st.kind == .directory) {
                    self.common_dir = try realPathOr(gpa, io, msg, dotgit);
                    self.main_root = try realPathOr(gpa, io, msg, dir);
                    return self;
                }
                const gitdir = readGitdirFile(gpa, io, dotgit, dir) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NotAGitdirFile => return refuse(gpa, msg, "{s} has no `gitdir:` line", .{dotgit}),
                    else => return refuse(gpa, msg, "cannot read {s}: {s}", .{ dotgit, @errorName(e) }),
                };
                defer gpa.free(gitdir);
                // A `.git` file whose gitdir is gone (the main repo moved or was
                // deleted) is stale: refuse rather than guess it is a submodule.
                Io.Dir.cwd().access(io, gitdir, .{}) catch {
                    return refuse(gpa, msg, "stale .git file: gitdir {s} does not exist", .{gitdir});
                };
                const commondir_file = try Io.Dir.path.join(gpa, &.{ gitdir, "commondir" });
                defer gpa.free(commondir_file);
                const rel = readTrimmed(gpa, io, commondir_file) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // No `commondir` beside an EXISTING gitdir: not a linked
                    // worktree (a submodule's `.git` file) — this dir is its
                    // own main checkout.
                    error.FileNotFound => {
                        self.common_dir = try realPathOr(gpa, io, msg, gitdir);
                        self.main_root = try realPathOr(gpa, io, msg, dir);
                        return self;
                    },
                    else => return refuse(gpa, msg, "cannot read {s}: {s}", .{ commondir_file, @errorName(e) }),
                };
                defer gpa.free(rel);
                const common = try Io.Dir.path.resolveAlloc(gpa, &.{ gitdir, rel });
                defer gpa.free(common);
                self.common_dir = try realPathOr(gpa, io, msg, common);
                if (std.mem.eql(u8, Io.Dir.path.basename(self.common_dir.?), ".git"))
                    self.main_root = try gpa.dupe(u8, Io.Dir.path.dirname(self.common_dir.?).?);
                return self;
            } else |_| {}
            dir = Io.Dir.path.dirname(dir) orelse break;
        }
        // Not in a git repository: the start dir is "main", and no other tree exists.
        self.main_root = try realPathOr(gpa, io, msg, start);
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

        const joined = try Io.Dir.path.resolveAlloc(arena, &.{ base, tree });
        const p = realPath(arena, io, joined) catch |e|
            return refuseUnless(e, arena, msg, "tree '{s}' refused: no such directory", .{tree});
        if (self.main_root) |m| if (std.mem.eql(u8, p, m)) return m;

        const not_worktree = "tree '{s}' refused: not \"main\" and not a linked worktree of this repository ({s})";
        const dotgit = try Io.Dir.path.join(arena, &.{ p, ".git" });
        const st = Io.Dir.cwd().statFile(io, dotgit, .{}) catch |e|
            return refuseUnless(e, arena, msg, not_worktree, .{ tree, "it has no .git" });
        if (st.kind != .file)
            return refuse(arena, msg, not_worktree, .{ tree, "its .git is a directory — a separate repository" });
        const gitdir = readGitdirFile(arena, io, dotgit, p) catch |e|
            return refuseUnless(e, arena, msg, not_worktree, .{ tree, "its .git file names no gitdir" });
        const gitdir_real = realPath(arena, io, gitdir) catch |e|
            return refuseUnless(e, arena, msg, not_worktree, .{ tree, "its gitdir does not exist" });
        const worktrees = try Io.Dir.path.join(arena, &.{ common, "worktrees" });
        if (!std.mem.eql(u8, Io.Dir.path.dirname(gitdir_real) orelse "", worktrees))
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir belongs to a different repository" });

        // The registration must point back at this very tree.
        const back_file = try Io.Dir.path.join(arena, &.{ gitdir_real, "gitdir" });
        const back = readTrimmed(arena, io, back_file) catch |e|
            return refuseUnless(e, arena, msg, not_worktree, .{ tree, "the repository has no registration for it" });
        const back_abs = try Io.Dir.path.resolveAlloc(arena, &.{ gitdir_real, back });
        const back_real = realPath(arena, io, back_abs) catch |e|
            return refuseUnless(e, arena, msg, not_worktree, .{ tree, "the repository's registration points at a missing path" });
        const dotgit_real = realPath(arena, io, dotgit) catch |e|
            return refuseUnless(e, arena, msg, not_worktree, .{ tree, "its .git could not be resolved" });
        if (!std.mem.eql(u8, back_real, dotgit_real))
            return refuse(arena, msg, not_worktree, .{ tree, "the repository registers that worktree at a different path" });
        return p;
    }

    pub const OpenError = error{
        /// The request is wrong (no git repo, not this repository's tree).
        Refused,
        /// The tree resolved but cannot be used (unopenable, no `.tracker/`).
        Unavailable,
        OutOfMemory,
    };

    /// The ONE tree-opening path (CLI `--tree`, MCP `tree`, GUI `--tree`): the
    /// "needs a git repository" policy, `resolve`, the open, and the
    /// `.tracker/` check, each with its message in `msg`. The caller closes the
    /// returned dir. `create_store` (only `trk init`) allows a missing
    /// `.tracker/`.
    pub fn open(self: *const Trees, arena: Allocator, tree: []const u8, base: []const u8, msg: *std.ArrayList(u8), create_store: bool) OpenError!Io.Dir {
        if (self.common_dir == null)
            return refuse(arena, msg, "--tree needs a git repository (the current directory is in none)", .{});
        const path = try self.resolve(arena, tree, base, msg);
        const dir = Io.Dir.cwd().openDir(self.io, path, .{}) catch |e| {
            if (isOom(e)) return error.OutOfMemory;
            try msg.print(arena, "trk: cannot open tree {s}\n", .{path});
            return error.Unavailable;
        };
        if (!create_store) dir.access(self.io, tracker_subdir, .{}) catch {
            dir.close(self.io);
            try msg.print(arena, "trk: no {s}/ at {s} — that tree has no store (`trk init` run in it creates one)\n", .{ tracker_subdir, path });
            return error.Unavailable;
        };
        return dir;
    }
};

const tracker_subdir = ".tracker";

/// Append `trk: <msg>` to `msg` and return `error.Refused`. The one refusal
/// helper for tree resolution (discover, select, mcp, gui).
pub fn refuse(arena: Allocator, msg: *std.ArrayList(u8), comptime fmt: []const u8, a: anytype) error{ Refused, OutOfMemory } {
    msg.print(arena, "trk: " ++ fmt ++ "\n", a) catch return error.OutOfMemory;
    return error.Refused;
}

fn isOom(e: anyerror) bool {
    return e == error.OutOfMemory;
}

/// `refuse`, except an out-of-memory `e` passes through as itself.
fn refuseUnless(e: anyerror, arena: Allocator, msg: *std.ArrayList(u8), comptime fmt: []const u8, a: anytype) error{ Refused, OutOfMemory } {
    if (isOom(e)) return error.OutOfMemory;
    return refuse(arena, msg, fmt, a);
}

/// `realPath`, a failure other than OOM becoming a refusal naming the path.
fn realPathOr(gpa: Allocator, io: Io, msg: *std.ArrayList(u8), path: []const u8) error{ Refused, OutOfMemory }![]u8 {
    return realPath(gpa, io, path) catch |e|
        return refuseUnless(e, gpa, msg, "cannot resolve {s}: {s}", .{ path, @errorName(e) });
}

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
