// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Store selection for one CLI invocation: the global `--tree` flag, help
//! routing, the resolver (`discover.Trees`, shared with the MCP server), the
//! `.tracker/` check and the exit-code mapping. main.zig and the tests both call
//! `select`, so the tested path IS the shipped path.

const std = @import("std");
const Io = std.Io;
const tracker = @import("tracker");
const cli = @import("cli.zig");
const discover = @import("discover.zig");

pub const Selected = struct {
    root: discover.Root,
    /// argv without a leading `--tree <v>`.
    argv: []const []const u8,
};

pub const Result = union(enum) {
    ok: Selected,
    /// Nothing to run: the reason is in `err`, the status is this.
    fail: cli.ExitCode,
};

/// True iff `--help`/`-h` appears among `rest`, or it is the `help` verb.
pub fn wantsHelp(rest: []const []const u8) bool {
    if (rest.len == 0) return true; // no verb: usage
    if (std.mem.eql(u8, rest[0], "help")) return true;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    }
    return false;
}

/// Choose the store root for `args` (argv minus the program name). `start` is
/// the cwd as a directory handle and `cwd_path` its absolute path (relative
/// `--tree` paths are relative to it). Messages for a `.fail` go to `err`.
/// Exit classes: a wrong request (bad/missing value, no git repo, a tree that is
/// not this repository's) is `request`; a resolved tree that cannot be opened
/// or has no `.tracker/` is `unavailable`.
pub fn select(
    gpa: std.mem.Allocator,
    io: Io,
    start: Io.Dir,
    cwd_path: []const u8,
    args: []const []const u8,
    err: *std.ArrayList(u8),
) !Result {
    const split = cli.splitTreeFlag(args) catch |e| {
        try err.print(gpa, "trk: {s}\n", .{switch (e) {
            error.MissingValue => "--tree needs a value: \"main\" or the path of a linked worktree",
            error.Twice => "--tree was given twice",
        }});
        return .{ .fail = .request };
    };
    const argv = split.rest;
    // Help (including `help` and no verb) never opens a store, so it ignores `--tree`.
    const tree = if (wantsHelp(argv)) null else split.tree;

    const t = tree orelse return .{ .ok = .{ .root = discover.findRoot(io, start), .argv = argv } };

    if (std.mem.eql(u8, argv[0], "mcp-serve")) {
        try err.print(gpa, "trk: --tree does not apply to mcp-serve — MCP takes a `tree` argument on every call\n", .{});
        return .{ .fail = .request };
    }
    var trees = try discover.Trees.init(gpa, io, cwd_path);
    defer trees.deinit();
    return selectWith(&trees, gpa, io, cwd_path, t, argv, err);
}

/// The tree-resolution half of `select`, given the repository's `Trees`
/// (separate so a test can hand-build one, e.g. with no git repository).
pub fn selectWith(
    trees: *const discover.Trees,
    gpa: std.mem.Allocator,
    io: Io,
    cwd_path: []const u8,
    t: []const u8,
    argv: []const []const u8,
    err: *std.ArrayList(u8),
) !Result {
    if (trees.common_dir == null) {
        try err.print(gpa, "trk: --tree needs a git repository (the current directory is in none)\n", .{});
        return .{ .fail = .request };
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msg: std.ArrayList(u8) = .empty;
    const path = trees.resolve(arena, t, cwd_path, &msg) catch |e| switch (e) {
        error.Refused => {
            try err.appendSlice(gpa, msg.items);
            return .{ .fail = .request };
        },
        else => |x| return x,
    };
    const dir = Io.Dir.cwd().openDir(io, path, .{}) catch {
        try err.print(gpa, "trk: cannot open tree {s}\n", .{path});
        return .{ .fail = .unavailable };
    };
    const is_init = std.mem.eql(u8, argv[0], "init");
    if (!is_init) dir.access(io, tracker.store.tracker_subdir, .{}) catch {
        dir.close(io);
        try err.print(gpa, "trk: no {s}/ at {s} — that tree has no store (`trk --tree {s} init` creates one)\n", .{ tracker.store.tracker_subdir, path, t });
        return .{ .fail = .unavailable };
    };
    return .{ .ok = .{ .root = .{ .dir = dir, .owned = true }, .argv = argv } };
}
