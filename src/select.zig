// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! One `trk` invocation, after argv: the global `--tree` flag, help routing,
//! the store-free verbs, store selection (`discover`: walk-up, or the resolver
//! shared with the MCP server and the GUI), load, run, and the exit-code
//! mapping. main.zig and the tests both call `invoke`, so the tested path IS
//! the shipped path.

const std = @import("std");
const Io = std.Io;
const tracker = @import("tracker");
const cli = @import("cli.zig");
const discover = @import("discover.zig");

/// True iff `--help`/`-h` appears among `rest`, or it is the `help` verb.
pub fn wantsHelp(rest: []const []const u8) bool {
    if (rest.len == 0) return true; // no verb: usage
    if (std.mem.eql(u8, rest[0], "help")) return true;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    }
    return false;
}

/// The global `--tree <v>` / `--tree=<v>` flag, honoured only as the leading
/// argument (before the verb); `rest` is argv without it. `error.MissingValue`
/// when it has no (or an empty, or `-`-leading) value; `error.Twice` when repeated.
pub fn splitTreeFlag(args: []const []const u8) error{ MissingValue, Twice }!struct { tree: ?[]const u8, rest: []const []const u8 } {
    if (args.len == 0) return .{ .tree = null, .rest = args };
    var tree: []const u8 = undefined;
    var rest: []const []const u8 = undefined;
    if (std.mem.startsWith(u8, args[0], "--tree=")) {
        tree = args[0]["--tree=".len..];
        rest = args[1..];
        if (tree.len == 0) return error.MissingValue;
    } else if (std.mem.eql(u8, args[0], "--tree")) {
        // A `-`-leading value is a flag, not a tree (as `Cli.resolve` treats a
        // `-`-leading id), so `--tree --help list` never eats `--help`.
        if (args.len < 2 or args[1].len == 0 or args[1][0] == '-') return error.MissingValue;
        tree = args[1];
        rest = args[2..];
    } else return .{ .tree = null, .rest = args };
    if (rest.len > 0 and (std.mem.eql(u8, rest[0], "--tree") or std.mem.startsWith(u8, rest[0], "--tree="))) return error.Twice;
    return .{ .tree = tree, .rest = rest };
}

/// True iff `TRK_READONLY` is set to any non-empty value. Fails CLOSED: a
/// lookup that fails for any reason other than the variable being absent
/// (e.g. out of memory) means read-only, never writable.
pub fn envReadOnly(environ: std.process.Environ, gpa: std.mem.Allocator) bool {
    return readOnlyFrom(gpa, environ.getAlloc(gpa, "TRK_READONLY"));
}

pub fn readOnlyFrom(gpa: std.mem.Allocator, looked_up: std.process.Environ.GetAllocError![]u8) bool {
    const val = looked_up catch |e| return e != error.EnvironmentVariableMissing;
    defer gpa.free(val);
    return val.len != 0;
}

/// What one invocation produced: `out` is stdout, `warn` then `err` stderr.
pub const Invoked = struct {
    code: cli.ExitCode,
    out: []u8,
    warn: []u8,
    err: []u8,

    pub fn deinit(self: Invoked, gpa: std.mem.Allocator) void {
        gpa.free(self.out);
        gpa.free(self.warn);
        gpa.free(self.err);
    }
};

/// Run `args` (argv minus the program name) end to end. `start` is the cwd as
/// a directory handle and `cwd_path` its absolute path (relative `--tree`
/// paths are relative to it). Only out-of-memory is an error; everything else
/// is a code plus a message. Exit classes: a wrong request (bad/missing value,
/// no git repo, a tree that is not this repository's) is `request`; a resolved
/// tree that cannot be opened or has no `.tracker/` is `unavailable`.
pub fn invoke(
    gpa: std.mem.Allocator,
    io: Io,
    start: Io.Dir,
    cwd_path: []const u8,
    args: []const []const u8,
    read_only: bool,
    stdin: Io.File,
) error{OutOfMemory}!Invoked {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var warn: std.ArrayList(u8) = .empty;
    errdefer warn.deinit(gpa);
    var err: std.ArrayList(u8) = .empty;
    errdefer err.deinit(gpa);
    const code = try invokeInto(gpa, io, start, cwd_path, args, read_only, stdin, &out, &warn, &err);
    return .{ .code = code, .out = try out.toOwnedSlice(gpa), .warn = try warn.toOwnedSlice(gpa), .err = try err.toOwnedSlice(gpa) };
}

fn invokeInto(
    gpa: std.mem.Allocator,
    io: Io,
    start: Io.Dir,
    cwd_path: []const u8,
    args: []const []const u8,
    read_only: bool,
    stdin: Io.File,
    out: *std.ArrayList(u8),
    warn: *std.ArrayList(u8),
    err: *std.ArrayList(u8),
) error{OutOfMemory}!cli.ExitCode {
    const split = splitTreeFlag(args) catch |e| {
        try err.print(gpa, "trk: {s}\n", .{switch (e) {
            error.MissingValue => "--tree needs a value: \"main\" or the path of a linked worktree",
            error.Twice => "--tree was given twice",
        }});
        return .request;
    };
    const argv = split.rest;
    const help = wantsHelp(argv);

    if (!help and split.tree != null and std.mem.eql(u8, argv[0], "mcp-serve")) {
        try err.print(gpa, "trk: --tree does not apply to mcp-serve — MCP takes a `tree` argument on every call\n", .{});
        return .request;
    }

    // Store-free verbs (`version`, `mcp-serve`'s argument errors) run before any
    // store is discovered or loaded: they work outside a repo and on a broken
    // store. A leading `--tree` was split off first, so it cannot hide one.
    if (cli.Cli.isStoreFree(argv)) {
        const result = cli.Cli.runStoreFree(gpa, io, out, read_only, argv);
        return finish(gpa, err, result);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Help (including `help` and no verb) never opens a store, so it ignores `--tree`.
    const tree = if (help) null else split.tree;
    var root: discover.Root = undefined;
    if (tree) |t| {
        var imsg: std.ArrayList(u8) = .empty; // gpa-owned (Trees.init)
        defer imsg.deinit(gpa);
        var trees = discover.Trees.init(gpa, io, cwd_path, &imsg) catch |e| switch (e) {
            error.Refused => {
                try err.appendSlice(gpa, imsg.items);
                return .request;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer trees.deinit();
        var omsg: std.ArrayList(u8) = .empty; // arena-owned (Trees.open)
        const dir = trees.open(arena, t, cwd_path, &omsg, std.mem.eql(u8, argv[0], "init")) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try err.appendSlice(gpa, omsg.items);
            return if (e == error.Refused) .request else .unavailable;
        };
        root = .{ .dir = dir, .owned = true };
    } else {
        root = discover.findRoot(gpa, io, start) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try err.print(gpa, "trk: cannot locate the store: {s}\n", .{@errorName(e)});
                return .unavailable;
            },
        };
    }
    defer if (root.owned) root.dir.close(io);

    var store = tracker.Store.open(gpa, io, root.dir);
    defer store.deinit();
    store.load() catch |e| {
        if (e == error.LockResourcesExhausted) {
            try err.appendSlice(gpa, cli.lock_resources_message);
        } else try err.print(gpa, "trk: failed to load store: {s}\n", .{@errorName(e)});
        return .unavailable;
    };
    // Everything the fold tolerated but a human should see (malformed config,
    // self-wait cycles, ghosts, withheld stale events, unknown ops) — non-fatal,
    // one warning each. See `cli.appendLoadWarnings`.
    cli.appendLoadWarnings(gpa, &store, warn) catch {};

    // `warn` is a separate stderr-bound buffer so a warning (e.g. `trk add`'s
    // arc-less note) can never land on stdout, which stays scriptable.
    var c = cli.Cli{
        .gpa = gpa,
        .io = io,
        .store = &store,
        .dir = root.dir,
        .out = out,
        .warn = warn,
        .read_only = read_only,
        // Only ever read when a `--body -` is actually parsed, so an ordinary
        // command never blocks waiting on a terminal that will not send EOF.
        .stdin = stdin,
    };
    defer c.prereq_scratch.deinit(gpa);
    return finish(gpa, err, c.run(argv));
}

/// Map a verb's outcome to its exit code. A CliError already put its clean
/// message in `out`; anything else (OOM, write failure) gets a terse note.
fn finish(gpa: std.mem.Allocator, err: *std.ArrayList(u8), result: anytype) error{OutOfMemory}!cli.ExitCode {
    if (result) |_| return .ok else |e| {
        if (!cli.hasCleanMessage(e)) try err.print(gpa, "trk: error: {s}\n", .{@errorName(e)});
        return cli.exitCodeFor(e);
    }
}
