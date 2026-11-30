// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `trk` — the issue-tracker CLI entry point.
//!
//! Thin shell: build an `Io`, open the store rooted at cwd, parse argv (minus
//! the program name), run the CLI core (`cli.zig`), flush its accumulated output
//! to stdout, and map the outcome to an exit status (no stack trace on user
//! error). The contract is `cli.ExitCode`: 0 answered, 1 the request was wrong
//! or a check verb found something, 2 a compacted id, 3 trk could not operate
//! (store load failed, git unusable, compact's self-verify, OOM/IO failure).
//! Pre-dispatch failures (argv/cwd, mcp-serve startup) propagate out of `main`
//! as Zig errors and are left to the runtime. All logic + the projections live
//! in cli.zig so they're testable against an in-memory buffer.

const std = @import("std");
const tracker = @import("tracker");
const cli = @import("cli.zig");
const discover = @import("discover.zig");
const mcp = @import("mcp.zig");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    // argv minus the program name.
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer it.deinit();
    _ = it.skip(); // program name
    var args: std.ArrayList([]const u8) = .empty;
    defer {
        for (args.items) |a| gpa.free(a);
        args.deinit(gpa);
    }
    while (it.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));

    // `trk mcp-serve` (without --help) runs the MCP server instead of one
    // command: it opens a store per call, for the tree each call names, so no
    // store is discovered or loaded here.
    if (args.items.len >= 1 and std.mem.eql(u8, args.items[0], "mcp-serve") and !wantsHelp(args.items[1..])) {
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        var server = try mcp.Server.init(gpa, io, cwd, isReadOnly(init.minimal.environ, gpa));
        defer server.deinit();
        var in_buf: [64 * 1024]u8 = undefined;
        var in = std.Io.File.stdin().reader(io, &in_buf);
        var out_buf: [64 * 1024]u8 = undefined;
        var out = std.Io.File.stdout().writer(io, &out_buf);
        server.serve(&in.interface, &out.interface) catch |e| {
            try printErr(io, gpa, "trk: mcp-serve: {s}\n", .{@errorName(e)});
            return @intFromEnum(cli.ExitCode.unavailable);
        };
        return @intFromEnum(cli.ExitCode.ok);
    }

    // Global `--tree main|<path>` (leading, before the verb): select the store
    // exactly as the MCP server's `tree` argument does — same resolver
    // (`discover.Trees.resolve`), no walk-up. Without it, the store root is the
    // nearest ancestor (cwd first, then up) holding a `.tracker/` dir —
    // git-style, so `trk` runs from any subdirectory of the repo — bounded at a
    // linked git-worktree's root (see discover.zig) so an agent worktree's
    // discovery can never escape into an enclosing repo's live tracker.
    const split = cli.splitTreeFlag(args.items) catch {
        try printErr(io, gpa, "trk: --tree needs a value: \"main\" or the path of a linked worktree\n", .{});
        return @intFromEnum(cli.ExitCode.request);
    };
    var tree_arg = split.tree;
    const argv = split.rest;
    // Help never opens a store, so a help request ignores `--tree`.
    if (wantsHelp(argv)) tree_arg = null;

    var tree_dir: ?std.Io.Dir = null;
    defer if (tree_dir) |d| d.close(io);
    if (tree_arg) |t| {
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        var trees = try discover.Trees.init(gpa, io, cwd);
        defer trees.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var msg: std.ArrayList(u8) = .empty;
        const path = trees.resolve(arena, t, &msg) catch |e| switch (e) {
            error.Refused => {
                std.Io.File.stderr().writeStreamingAll(io, msg.items) catch {};
                return @intFromEnum(cli.ExitCode.unavailable);
            },
            else => |x| return x,
        };
        tree_dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch {
            try printErr(io, gpa, "trk: cannot open tree {s}\n", .{path});
            return @intFromEnum(cli.ExitCode.unavailable);
        };
        const is_init = argv.len >= 1 and std.mem.eql(u8, argv[0], "init");
        if (!is_init) tree_dir.?.access(io, tracker.store.tracker_subdir, .{}) catch {
            try printErr(io, gpa, "trk: no {s}/ at {s} — that tree has no store (`trk --tree {s} init` creates one)\n", .{ tracker.store.tracker_subdir, path, t });
            return @intFromEnum(cli.ExitCode.unavailable);
        };
    }
    const root: discover.Root = if (tree_dir) |d| .{ .dir = d, .owned = false } else discover.findRoot(io, std.Io.Dir.cwd());
    const dir = root.dir;
    defer if (root.owned) dir.close(io);

    var store = tracker.Store.open(gpa, io, dir);
    defer store.deinit();
    store.load() catch |e| {
        try printErr(io, gpa, "trk: failed to load store: {s}\n", .{@errorName(e)});
        return @intFromEnum(cli.ExitCode.unavailable);
    };
    // Everything the fold tolerated but a human should see (malformed config,
    // self-wait cycles, ghosts, withheld stale events, unknown ops) — non-fatal,
    // one warning each. See `cli.appendLoadWarnings`.
    {
        var load_warn: std.ArrayList(u8) = .empty;
        defer load_warn.deinit(gpa);
        cli.appendLoadWarnings(gpa, &store, &load_warn) catch {};
        std.Io.File.stderr().writeStreamingAll(io, load_warn.items) catch {};
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // Separate stderr-bound buffer (currently: the `trk add` arc-less
    // warning) so it can never land on stdout, which stays scriptable
    // (`ID=$(trk add "x")`).
    var warn: std.ArrayList(u8) = .empty;
    defer warn.deinit(gpa);

    // `TRK_READONLY=1` (any non-empty value) refuses every mutating verb —
    // the belt-and-suspenders layer over the worktree-boundary discovery fix
    // above: the orchestrator sets this in a dispatched agent's env so a
    // mutation can't land in the live tracker regardless of which root
    // discovery resolves to.
    const read_only = isReadOnly(init.minimal.environ, gpa);

    var c = cli.Cli{
        .gpa = gpa,
        .io = io,
        .store = &store,
        .dir = dir,
        .out = &out,
        .warn = &warn,
        .read_only = read_only,
        // Only ever read when a `--body -` is actually parsed, so an ordinary
        // command never blocks waiting on a terminal that will not send EOF.
        .stdin = std.Io.File.stdin(),
    };
    defer c.prereq_scratch.deinit(gpa);

    const result = c.run(argv);

    // Flush whatever the CLI produced. Error messages are appended to `out` by
    // the CLI itself, so a failed command still has a clean message to print.
    std.Io.File.stdout().writeStreamingAll(io, out.items) catch {};
    std.Io.File.stderr().writeStreamingAll(io, warn.items) catch {};

    if (result) |_| {
        return @intFromEnum(cli.ExitCode.ok);
    } else |e| {
        // CompactedId (`trk show` on a graduated id) is its own status: the id
        // resolved, its record is already in `out`. See `cli.ExitCode`.
        // CliErrors already put a clean message in `out` (flushed above); for
        // anything else (OOM, write failure) emit a terse note to stderr.
        if (!cli.hasCleanMessage(e)) try printErr(io, gpa, "trk: error: {s}\n", .{@errorName(e)});
        return @intFromEnum(cli.exitCodeFor(e));
    }
}

fn wantsHelp(rest: []const []const u8) bool {
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    }
    return false;
}

/// True iff `TRK_READONLY` is set in the environment to any non-empty value.
/// Cross-platform (works on Windows too) via `Environ.getAlloc`; the looked-up
/// value itself is never needed, only its presence, so it's freed immediately.
fn isReadOnly(environ: std.process.Environ, gpa: std.mem.Allocator) bool {
    const val = environ.getAlloc(gpa, "TRK_READONLY") catch return false;
    defer gpa.free(val);
    return val.len != 0;
}

/// Format + write a message to stderr. gpa-allocated (not a fixed stack
/// buffer) so a longer message — e.g. the self-wait warning, whose two
/// 26-char ULIDs alone push it past a 256-byte buffer, which is exactly the
/// bug that made `Store.self_wait_cycles` silently produce NO visible output
/// (found 2026-07-29): `std.fmt.bufPrint` returns `error.NoSpaceLeft` on
/// overflow, and a `catch return;` on a fixed buffer swallows that error,
/// eating the entire message rather than truncating or growing it. A
/// visibility mechanism that can silently fail to print is worse than no
/// mechanism — allocating avoids the size class of bug outright, and this
/// path only runs on the console-error tail, not a hot loop.
fn printErr(io: std.Io, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = std.fmt.allocPrint(gpa, fmt, args) catch return;
    defer gpa.free(s);
    std.Io.File.stderr().writeStreamingAll(io, s) catch {};
}
