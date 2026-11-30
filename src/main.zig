// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `trk` — the issue-tracker CLI entry point.
//!
//! Thin shell: build an `Io`, pick the store (`select.zig`: the global `--tree`,
//! else walk-up from cwd), take argv (minus the program name), run the CLI core (`cli.zig`), flush its accumulated output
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
const select = @import("select.zig");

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
    if (args.items.len >= 1 and std.mem.eql(u8, args.items[0], "mcp-serve") and !hasHelpFlag(args.items[1..])) {
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        var server = try mcp.Server.init(gpa, io, cwd, isReadOnly(init.minimal.environ, gpa));
        defer server.deinit();
        // Baseline from the running image, path for per-call re-stats; the
        // check stays off if either is unavailable.
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.process.executablePath(io, &exe_buf)) |n| {
            // Replaced before this read: Linux names the image "<path> (deleted)".
            // The baseline comes from the image, so the bare path still detects it.
            const suffix = " (deleted)";
            const raw = exe_buf[0..n];
            const exe_path = if (std.mem.endsWith(u8, raw, suffix)) raw[0 .. raw.len - suffix.len] else raw;
            if (std.process.openExecutable(io, .{})) |img| {
                defer img.close(io);
                if (img.stat(io)) |st| try server.watchExecutable(exe_path, st) else |_| {}
            } else |_| {}
        } else |_| {}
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

    // Verbs marked `store_free` in the verb table (`version`, and its
    // `--version` alias) run here, before any store is discovered or loaded:
    // they work outside a repo and on a broken store, and every shape of their
    // arguments (help, flag errors) goes through the same cli.zig routing.
    if (cli.Cli.isStoreFree(args.items)) {
        var vout: std.ArrayList(u8) = .empty;
        defer vout.deinit(gpa);
        const result = cli.Cli.runStoreFree(gpa, io, &vout, isReadOnly(init.minimal.environ, gpa), args.items);
        std.Io.File.stdout().writeStreamingAll(io, vout.items) catch {};
        if (result) |_| return @intFromEnum(cli.ExitCode.ok) else |e| {
            if (!cli.hasCleanMessage(e)) try printErr(io, gpa, "trk: error: {s}\n", .{@errorName(e)});
            return @intFromEnum(cli.exitCodeFor(e));
        }
    }

    // Pick the store: the global `--tree main|<path>` (leading, before the verb)
    // or, without it, git-style walk-up from cwd (bounded at a linked worktree's
    // root, see discover.zig). All of it lives in `select.zig` so the tests run
    // the same code.
    const cwd_path = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_path);
    var sel_err: std.ArrayList(u8) = .empty;
    defer sel_err.deinit(gpa);
    const picked = try select.select(gpa, io, std.Io.Dir.cwd(), cwd_path, args.items, &sel_err);
    const chosen = switch (picked) {
        .ok => |s| s,
        .fail => |code| {
            std.Io.File.stderr().writeStreamingAll(io, sel_err.items) catch {};
            return @intFromEnum(code);
        },
    };
    const argv = chosen.argv;
    const root = chosen.root;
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

fn hasHelpFlag(rest: []const []const u8) bool {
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
