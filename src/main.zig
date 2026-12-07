// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `trk` — the issue-tracker CLI entry point.
//!
//! Thin shell: build an `Io`, take argv (minus the program name), hand it to
//! `select.invoke` (the global `--tree`, else walk-up from cwd; then the CLI
//! core in `cli.zig`), flush its output and return its exit status (no stack
//! trace on user error). The contract is `cli.ExitCode`: 0 answered, 1 the request was wrong
//! or a check verb found something, 2 a compacted id, 3 trk could not operate
//! (store load failed, git unusable, compact's self-verify, OOM/IO failure).
//! Pre-dispatch failures (argv/cwd, OOM) propagate out of `main` as Zig errors
//! and are left to the runtime. All logic + the projections live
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

    // Bare `trk mcp-serve` runs the MCP server instead of one
    // command: it opens a store per call, for the tree each call names, so no
    // store is discovered or loaded here.
    if (args.items.len >= 1 and std.mem.eql(u8, args.items[0], "mcp-serve") and args.items.len == 1) {
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        var refusal: std.ArrayList(u8) = .empty;
        defer refusal.deinit(gpa);
        var server = mcp.Server.init(gpa, io, cwd, select.envReadOnly(init.minimal.environ, gpa), &refusal) catch |e| switch (e) {
            error.Refused => {
                std.Io.File.stderr().writeStreamingAll(io, refusal.items) catch {};
                return @backingInt(cli.ExitCode.unavailable);
            },
            error.OutOfMemory => return e,
        };
        defer server.deinit();
        // Baseline from the running image, path for per-call re-stats; the
        // check stays off if either is unavailable.
        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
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
            return @backingInt(cli.ExitCode.unavailable);
        };
        return @backingInt(cli.ExitCode.ok);
    }

    // Everything else — `--tree`, store-free verbs, discovery, load, run — is
    // `select.invoke`, which the tests call too.
    const cwd_path = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_path);
    // `TRK_READONLY=1` (any non-empty value) refuses every mutating verb —
    // the belt-and-suspenders layer over the worktree-boundary discovery fix
    // in discover.zig: the orchestrator sets this in a dispatched agent's env
    // so a mutation can't land in the live tracker regardless of which root
    // discovery resolves to.
    const result = try select.invoke(gpa, io, std.Io.Dir.cwd(), cwd_path, args.items, select.envReadOnly(init.minimal.environ, gpa), std.Io.File.stdin());
    defer result.deinit(gpa);
    std.Io.File.stdout().writeStreamingAll(io, result.out) catch {};
    std.Io.File.stderr().writeStreamingAll(io, result.warn) catch {};
    std.Io.File.stderr().writeStreamingAll(io, result.err) catch {};
    return @backingInt(result.code);
}

/// Format + write a message to stderr. gpa-allocated (not a fixed stack
/// buffer) so a longer message — e.g. the self-wait warning, whose two
/// 26-char ULIDs alone push it past a 256-byte buffer, which is exactly the
/// bug that made `Store.self_wait_cycles` silently produce NO visible output
/// (found 2026-07-29): `std.mem.print` returns `error.NoSpaceLeft` on
/// overflow, and a `catch return;` on a fixed buffer swallows that error,
/// eating the entire message rather than truncating or growing it. A
/// visibility mechanism that can silently fail to print is worse than no
/// mechanism — allocating avoids the size class of bug outright, and this
/// path only runs on the console-error tail, not a hot loop.
fn printErr(io: std.Io, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = gpa.print(fmt, args) catch return;
    defer gpa.free(s);
    std.Io.File.stderr().writeStreamingAll(io, s) catch {};
}
