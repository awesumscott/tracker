// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The GUI's data layer. Every read is one `Cli.dispatch` against a freshly
//! opened and loaded store, exactly as `src/mcp.zig`'s `callTool` does: never
//! the `Store` API for a query, so the GUI shows what the CLI and MCP show.
//! `--json` verbs decode into the structs below; a verb that refuses (or a
//! store that will not load) comes back as the refusal text, never an error
//! the view has to interpret. Load warnings ride alongside, separate from the
//! payload.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const tracker = @import("tracker");
const trk_cli = @import("trk_cli");
const discover = @import("trk_discover");

/// `"<what>: <error name>"` into `buf`, or `what` alone when it does not fit: the one wording of a
/// failure the status lines report.
pub fn fmtError(buf: []u8, what: []const u8, e: anyerror) []const u8 {
    return std.mem.print(buf, "{s}: {s}", .{ what, @errorName(e) }) catch what;
}

/// A task id: ULIDs are fixed length, so a selection is returned by value (never a borrowed slice
/// into memory a refresh resets).
pub const Id = [tracker.ulid.len]u8;

/// `s` as an `Id`; null when it is not the right length (a reply that is not one of ours).
pub fn idFrom(s: []const u8) ?Id {
    if (s.len != tracker.ulid.len) return null;
    return s[0..tracker.ulid.len].*;
}

/// `id` as a slice, valid as long as `id` is.
pub fn idSlice(id: *const ?Id) ?[]const u8 {
    return if (id.*) |*i| i else null;
}

// ---------------------------------------------------------------- shapes

/// A task as the `--json` verbs print it: `list`/`next` rows and `show` share
/// this one object (`list --json --no-body` swaps `body` for `body_len`;
/// `decision`/`arc` are present only when true; `holder`/`lease_ts` only while
/// leased; `seq` only inside an arc view). Unknown keys are ignored, so a
/// newer trk adding a field does not break an older GUI.
pub const Task = struct {
    id: []const u8,
    short: []const u8,
    title: []const u8,
    state: []const u8,
    /// Stored rank; null = unset (never a bare 0).
    priority: ?i64 = null,
    /// The rank the task is ordered at: 100 when unset, lifted by a stronger waiter.
    effective_priority: i64 = 100,
    lifted_by: ?[]const u8 = null,
    lifted_by_short: ?[]const u8 = null,
    body: []const u8 = "",
    body_len: ?usize = null,
    decision: bool = false,
    arc: bool = false,
    holder: ?[]const u8 = null,
    lease_ts: i64 = 0,
    seq: ?i64 = null,
    tags: []const []const u8 = &.{},
    /// Provenance edges are bare ids (decisions this task raised / tasks that
    /// raised this decision), not `Ref` objects.
    raises: Lenient([]const u8) = .{},
    raised_by: Lenient([]const u8) = .{},
    prereqs: Lenient(Ref) = .{},
    dependents: Lenient(Ref) = .{},
    arcs: Lenient(Ref) = .{},
    /// Present on a RULED decision only: who ruled (null = a ruling made before
    /// the field existed) and what the ruling cites (decision ids or doc refs).
    ruled_by: ?[]const u8 = null,
    cites: Lenient([]const u8) = .{},
    /// Doc references, left as raw JSON until a view needs their shape.
    docrefs: []const std.json.Value = &.{},

    /// True when a stronger waiter lifted the effective rank above the stored one.
    pub fn lifted(self: Task) bool {
        return self.lifted_by != null;
    }
};

/// An array whose elements decode one at a time: an element that does not match
/// `T` is skipped and counted instead of failing the whole array (a schema drift
/// in one edge must degrade the pane, not blank it).
pub fn Lenient(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []const T = &.{},
        /// Elements that did not decode.
        skipped: usize = 0,

        pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            const v = try std.json.Value.jsonParse(alloc, source, options);
            return jsonParseFromValue(alloc, v, options);
        }

        pub fn jsonParseFromValue(alloc: Allocator, v: std.json.Value, options: std.json.ParseOptions) !Self {
            if (v != .array) return error.UnexpectedToken;
            var out: std.ArrayList(T) = .empty;
            var skipped: usize = 0;
            for (v.array.items) |item| {
                const x = std.json.innerParseFromValue(T, alloc, item, options) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => {
                        skipped += 1;
                        continue;
                    },
                };
                try out.append(alloc, x);
            }
            return .{ .items = out.items, .skipped = skipped };
        }
    };
}

/// The rows of a `list`/`next` reply. `list --all` can include tombstone rows
/// of compacted tasks (`"compacted":true`, a different shape: nullable `short`,
/// `arcs` as bare ids); those are counted, not decoded. Rows decode one at a
/// time: a row that does not match `Task` is skipped and counted in `undecodable`
/// (a schema drift degrades the list instead of blanking it).
pub const TaskList = struct {
    tasks: []const Task = &.{},
    compacted: usize = 0,
    undecodable: usize = 0,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !TaskList {
        const v = try std.json.Value.jsonParse(alloc, source, options);
        return jsonParseFromValue(alloc, v, options);
    }

    pub fn jsonParseFromValue(alloc: Allocator, v: std.json.Value, options: std.json.ParseOptions) !TaskList {
        if (v != .array) return error.UnexpectedToken;
        var out: std.ArrayList(Task) = .empty;
        var skipped: usize = 0;
        var bad: usize = 0;
        for (v.array.items) |item| {
            if (item == .object) if (item.object.get("compacted")) |c| if (c == .bool and c.bool) {
                skipped += 1;
                continue;
            };
            const t = std.json.innerParseFromValue(Task, alloc, item, options) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => {
                    bad += 1;
                    continue;
                },
            };
            try out.append(alloc, t);
        }
        return .{ .tasks = out.items, .compacted = skipped, .undecodable = bad };
    }
};

/// A one-line task reference: an edge target in `show`/`list` rows.
pub const Ref = struct {
    id: []const u8,
    short: []const u8,
    title: []const u8,
    state: []const u8,
    seq: ?i64 = null,
};

/// `show --json` of a COMPACTED id (exit 2, the record on stdout): what the
/// tombstone index kept. `arcs` are bare ids; the ruling fields appear only when recorded.
pub const Tombstone = struct {
    compacted: bool = true,
    id: []const u8,
    short: ?[]const u8 = null,
    title: []const u8,
    /// The state it was collected in (`dropped`, `done`, ...).
    was: []const u8 = "",
    arcs: Lenient([]const u8) = .{},
    decision: bool = false,
    ruled_by: ?[]const u8 = null,
    cites: Lenient([]const u8) = .{},
    src: []const u8 = "",
    collected_ts: i64 = 0,
    /// The final body `compact` recorded (null = none was).
    body: ?[]const u8 = null,
};

/// One node of `tree --json`: nested; a node reached again carries `seen`.
/// Children decode one at a time, like `Lenient`: a child that does not match is skipped and counted in
/// `skipped` (its own subtree is lost with it) instead of failing the whole tree. A node missing
/// `id`/`short`/`title`/`state` is such a child; the ROOT failing is a failed decode.
pub const TreeNode = struct {
    id: []const u8,
    short: []const u8,
    title: []const u8,
    state: []const u8,
    seen: bool = false,
    children: []const TreeNode = &.{},
    /// Children of this node that did not decode.
    skipped: usize = 0,
    /// On a child: "in" (a direct member of the arc above, with `seq`) or "needs" (a prereq).
    via: ?[]const u8 = null,
    seq: ?i64 = null,
    /// Arc facts (the store's own answers; present on arc nodes only): `arc` true, and
    /// the rest default to the values of a plain task.
    arc: bool = false,
    standing: bool = false,
    drained: bool = false,
    done: usize = 0,
    total: usize = 0,
    compacted_count: usize = 0,
    /// A declared decision (an open one reads `[?]`); `tree --json` emits it, only when true.
    decision: bool = false,
    parents: []const []const u8 = &.{},

    pub const ParseError = std.json.ParseFromValueError;

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !TreeNode {
        const v = try std.json.Value.jsonParse(alloc, source, options);
        return jsonParseFromValue(alloc, v, options);
    }

    pub fn jsonParseFromValue(alloc: Allocator, v: std.json.Value, options: std.json.ParseOptions) ParseError!TreeNode {
        if (v != .object) return error.UnexpectedToken;
        const o = v.object;
        var n: TreeNode = .{
            .id = try str(o, "id"),
            .short = try str(o, "short"),
            .title = try str(o, "title"),
            .state = try str(o, "state"),
        };
        if (o.get("seen")) |s| if (s == .bool) {
            n.seen = s.bool;
        };
        if (o.get("via")) |x| if (x == .string) {
            n.via = x.string;
        };
        if (o.get("seq")) |x| if (x == .integer) {
            n.seq = x.integer;
        };
        if (o.get("arc")) |x| if (x == .bool) {
            n.arc = x.bool;
        };
        if (o.get("decision")) |x| if (x == .bool) {
            n.decision = x.bool;
        };
        if (o.get("standing")) |x| if (x == .bool) {
            n.standing = x.bool;
        };
        if (o.get("drained")) |x| if (x == .bool) {
            n.drained = x.bool;
        };
        if (o.get("progress")) |x| if (x == .object) {
            n.done = count(x.object, "done");
            n.total = count(x.object, "total");
        };
        n.compacted_count = count(o, "compacted_count");
        if (o.get("parents")) |x| if (x == .array) {
            var ps: std.ArrayList([]const u8) = .empty;
            for (x.array.items) |p| if (p == .string) try ps.append(alloc, p.string);
            n.parents = ps.items;
        };
        if (o.get("children")) |c| {
            if (c != .array) return error.UnexpectedToken;
            var out: std.ArrayList(TreeNode) = .empty;
            for (c.array.items) |item| {
                const k = jsonParseFromValue(alloc, item, options) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => {
                        n.skipped += 1;
                        continue;
                    },
                };
                try out.append(alloc, k);
            }
            n.children = out.items;
        }
        return n;
    }

    fn count(o: std.json.ObjectMap, key: []const u8) usize {
        const x = o.get(key) orelse return 0;
        return if (x == .integer and x.integer >= 0) @intCast(x.integer) else 0;
    }

    fn str(o: std.json.ObjectMap, key: []const u8) ParseError![]const u8 {
        const x = o.get(key) orelse return error.MissingField;
        if (x != .string) return error.UnexpectedToken;
        return x.string;
    }

    /// Nodes in this subtree that did not decode, this one's children included.
    pub fn skippedTotal(self: TreeNode) usize {
        var n = self.skipped;
        for (self.children) |c| n += c.skippedTotal();
        return n;
    }
};

/// `trk tree --json` with no id: `{"roots":[node...]}`, the whole arc forest in one reply. Roots decode
/// one at a time like children (a bad root is skipped and counted in `skipped`).
pub const Forest = struct {
    roots: []const TreeNode = &.{},
    skipped: usize = 0,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !Forest {
        const v = try std.json.Value.jsonParse(alloc, source, options);
        return jsonParseFromValue(alloc, v, options);
    }

    pub fn jsonParseFromValue(alloc: Allocator, v: std.json.Value, options: std.json.ParseOptions) !Forest {
        if (v != .object) return error.UnexpectedToken;
        const rs = v.object.get("roots") orelse return error.MissingField;
        if (rs != .array) return error.UnexpectedToken;
        var out: Forest = .{};
        var list: std.ArrayList(TreeNode) = .empty;
        for (rs.array.items) |item| {
            const n = TreeNode.jsonParseFromValue(alloc, item, options) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => {
                    out.skipped += 1;
                    continue;
                },
            };
            try list.append(alloc, n);
        }
        out.roots = list.items;
        return out;
    }

    /// Nodes anywhere in the forest that did not decode.
    pub fn skippedTotal(self: Forest) usize {
        var n = self.skipped;
        for (self.roots) |r| n += r.skippedTotal();
        return n;
    }
};

// ---------------------------------------------------------------- replies

/// The text one dispatch produced.
pub const Raw = struct {
    gpa: Allocator,
    /// Verb output (or the verb's refusal message when `failed`).
    out: []u8,
    /// Load warnings, then whatever the verb wrote to its warning stream.
    warnings: []u8,
    failed: bool,

    pub fn deinit(self: *Raw) void {
        self.gpa.free(self.out);
        self.gpa.free(self.warnings);
        self.* = undefined;
    }
};

/// What `show --json` of one id answered: a live task, the tombstone record of a
/// compacted id (the verb exits 2 but the record is the answer, not an error), or
/// the refusal text.
pub const Shown = struct {
    gpa: Allocator,
    result: union(enum) {
        task: std.json.Parsed(Task),
        tombstone: std.json.Parsed(Tombstone),
        refused: []u8,
    },
    warnings: []u8,

    pub fn deinit(self: *Shown) void {
        switch (self.result) {
            .task => |*p| p.deinit(),
            .tombstone => |*p| p.deinit(),
            .refused => |m| self.gpa.free(m),
        }
        self.gpa.free(self.warnings);
        self.* = undefined;
    }
};

/// A decoded `--json` reply, or the refusal text.
pub fn Reply(comptime T: type) type {
    return struct {
        const Self = @This();
        gpa: Allocator,
        result: union(enum) {
            ok: std.json.Parsed(T),
            /// The verb's own message, or why decoding failed.
            refused: []u8,
        },
        warnings: []u8,

        pub fn deinit(self: *Self) void {
            switch (self.result) {
                .ok => |*p| p.deinit(),
                .refused => |m| self.gpa.free(m),
            }
            self.gpa.free(self.warnings);
            self.* = undefined;
        }

        pub fn value(self: *const Self) ?T {
            return switch (self.result) {
                .ok => |p| p.value,
                .refused => null,
            };
        }

        pub fn refusal(self: *const Self) ?[]const u8 {
            return switch (self.result) {
                .ok => null,
                .refused => |m| m,
            };
        }
    };
}

// ---------------------------------------------------------------- store

/// TEST-ONLY: the next N `loadStore` calls fail as if `Store.load` had.
pub var test_load_failures: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// The one place a Data query loads its store: the test seam fails HERE, in
/// place of `store.load()`, so a caller that mishandles a load error is caught.
fn loadStore(store: *tracker.Store) !void {
    if (builtin.is_test and test_load_failures > 0) {
        test_load_failures -= 1;
        return error.StoreLoadFailed;
    }
    return store.load();
}

fn isCliError(err: anyerror) bool {
    inline for (@typeInfo(trk_cli.CliError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

/// An opened store root. Each query re-opens and re-loads the store (one
/// load per call, like the MCP server), so a reply is never stale by more
/// than the call itself.
pub const Data = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    /// We opened `dir` (a walked-up ancestor or a `--tree`), so we close it.
    owned: bool,

    pub fn deinit(self: *Data) void {
        if (self.owned) self.dir.close(self.io);
        self.* = undefined;
    }

    /// Run `argv` (no program name) against the store; always read-only. A verb's own
    /// refusal (a `CliError`) is a `Raw` with `failed` set; a store that will not load, or any
    /// other error out of dispatch (out of memory, an I/O error), is returned as an error, so a
    /// live refresh reports it and retries instead of mistaking it for a refusal.
    pub fn run(self: *const Data, argv: []const []const u8) !Raw {
        const gpa = self.gpa;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var warn: std.ArrayList(u8) = .empty;
        errdefer warn.deinit(gpa);

        var store = tracker.Store.open(gpa, self.io, self.dir);
        defer store.deinit();
        try loadStore(&store);
        try trk_cli.appendLoadWarnings(gpa, &store, &warn);

        var c = trk_cli.Cli{
            .gpa = gpa,
            .io = self.io,
            .store = &store,
            .dir = self.dir,
            .out = &out,
            .warn = &warn,
            .read_only = true, // browse-only
            .body_dash_reads_stdin = false,
        };
        defer c.deinit();

        var failed = false;
        c.dispatch(argv) catch |e| {
            if (!isCliError(e)) return e; // not a refusal: `out` may hold a partial reply
            failed = true;
            // A CliError normally put its message in `out`; say so if one did not.
            if (out.items.len == 0) try out.print(gpa, "trk: error: {s}\n", .{@errorName(e)});
        };
        return finish(gpa, &out, &warn, failed);
    }

    fn finish(gpa: Allocator, out: *std.ArrayList(u8), warn: *std.ArrayList(u8), failed: bool) !Raw {
        const o = try out.toOwnedSlice(gpa);
        errdefer gpa.free(o);
        return .{ .gpa = gpa, .out = o, .warnings = try warn.toOwnedSlice(gpa), .failed = failed };
    }

    /// Run `verb` with `--json` plus `extra`, decoding stdout as `T`.
    pub fn decode(self: *const Data, comptime T: type, verb: []const u8, extra: []const []const u8) !Reply(T) {
        const gpa = self.gpa;
        var argv = try std.ArrayList([]const u8).initCapacity(gpa, extra.len + 2);
        defer argv.deinit(gpa);
        argv.appendAssumeCapacity(verb);
        argv.appendAssumeCapacity("--json");
        argv.appendSliceAssumeCapacity(extra);

        const raw = try self.run(argv.items);
        errdefer gpa.free(raw.warnings);
        defer gpa.free(raw.out);
        if (raw.failed) return .{ .gpa = gpa, .result = .{ .refused = try gpa.dupe(u8, raw.out) }, .warnings = raw.warnings };
        const parsed = std.json.parseFromSlice(T, gpa, raw.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| {
            const m = try gpa.print("trk-gui: could not decode `trk {s} --json` output: {s}\n", .{ verb, @errorName(e) });
            return .{ .gpa = gpa, .result = .{ .refused = m }, .warnings = raw.warnings };
        };
        return .{ .gpa = gpa, .result = .{ .ok = parsed }, .warnings = raw.warnings };
    }

    /// `trk list --json <extra...>`. Pass `--no-body` unless bodies are wanted.
    pub fn list(self: *const Data, extra: []const []const u8) !Reply(TaskList) {
        return self.decode(TaskList, "list", extra);
    }

    /// `trk next --json <extra...>`: the ready frontier, in dispatch order.
    pub fn next(self: *const Data, extra: []const []const u8) !Reply(TaskList) {
        return self.decode(TaskList, "next", extra);
    }

    /// `trk show <id> --json`, keeping a compacted id's tombstone record.
    pub fn showAny(self: *const Data, id: []const u8) !Shown {
        const gpa = self.gpa;
        const raw = try self.run(&.{ "show", "--json", id });
        errdefer gpa.free(raw.warnings);
        defer gpa.free(raw.out);
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const compacted = raw.failed and std.mem.startsWith(u8, raw.out, "{\"compacted\":true");
        if (raw.failed and !compacted) return .{ .gpa = gpa, .result = .{ .refused = try gpa.dupe(u8, raw.out) }, .warnings = raw.warnings };
        const failure: anyerror = blk: {
            if (compacted) {
                if (std.json.parseFromSlice(Tombstone, gpa, raw.out, opts)) |p|
                    return .{ .gpa = gpa, .result = .{ .tombstone = p }, .warnings = raw.warnings }
                else |e|
                    break :blk e;
            } else if (std.json.parseFromSlice(Task, gpa, raw.out, opts)) |p| {
                return .{ .gpa = gpa, .result = .{ .task = p }, .warnings = raw.warnings };
            } else |e| break :blk e;
        };
        if (failure == error.OutOfMemory) return error.OutOfMemory;
        const m = try gpa.print("trk-gui: could not decode `trk show --json {s}` output: {s}\n", .{ id, @errorName(failure) });
        return .{ .gpa = gpa, .result = .{ .refused = m }, .warnings = raw.warnings };
    }

    /// `trk show <id> --json`.
    pub fn show(self: *const Data, id: []const u8) !Reply(Task) {
        return self.decode(Task, "show", &.{id});
    }

    /// `trk tree <id> --json`.
    pub fn tree(self: *const Data, id: []const u8) !Reply(TreeNode) {
        return self.decode(TreeNode, "tree", &.{id});
    }

    /// `trk tree --json`: the whole arc forest, one load.
    pub fn forest(self: *const Data) !Reply(Forest) {
        return self.decode(Forest, "tree", &.{});
    }
};

// ---------------------------------------------------------------- opening

/// Opening result: a store, or the message to show instead.
pub const Opened = union(enum) {
    ok: Data,
    fail: []u8,

    pub fn deinit(self: *Opened, gpa: Allocator) void {
        switch (self.*) {
            .ok => |*d| d.deinit(),
            .fail => |m| gpa.free(m),
        }
    }
};

/// The command line: `--tree <v>` / `--tree=<v>` (once), plus prism's
/// `--mode <x>` / `--mode=<x>`, which `runApp` reads itself, and the flag `--mouse`. Anything else is an
/// error, so a misspelt `--tre main` never silently walks up. `bad` names the
/// offending argument for `UnknownArg`.
pub fn treeArg(args: []const []const u8, bad: *[]const u8) error{ MissingValue, Twice, UnknownArg }!?[]const u8 {
    var tree: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        bad.* = a;
        if (std.mem.startsWith(u8, a, "--tree=") or std.mem.eql(u8, a, "--tree")) {
            if (tree != null) return error.Twice;
            if (a.len > "--tree".len) {
                if (a.len == "--tree=".len) return error.MissingValue;
                tree = a["--tree=".len..];
            } else {
                if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') return error.MissingValue;
                i += 1;
                tree = args[i];
            }
        } else if (std.mem.startsWith(u8, a, "--mode=")) {
            // prism validates the value
        } else if (std.mem.eql(u8, a, "--mode")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
        } else if (std.mem.eql(u8, a, "--mouse")) {
            // terminal mouse reporting: read by `mouseArg`
        } else return error.UnknownArg;
    }
    return tree;
}

/// `--mouse`: turn terminal mouse reporting on. Off by default because reporting takes the terminal's own
/// text selection (and, on a Windows console, quick-edit); native mode has its own mouse.
pub fn mouseArg(args: []const []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, "--mouse")) return true;
    return false;
}

/// Choose the store for the process `args`: walk up from the cwd as `trk`
/// does, or `--tree main|<path>` through `discover.Trees` (the one shared
/// resolver; relative paths are relative to the cwd).
pub fn open(gpa: Allocator, io: Io, args: []const []const u8) !Opened {
    var bad: []const u8 = "";
    const tree = treeArg(args, &bad) catch |e| return .{ .fail = switch (e) {
        error.MissingValue => try gpa.dupe(u8, "trk-gui: --tree needs a value: \"main\" or the path of a linked worktree (--mode needs one too)\n"),
        error.Twice => try gpa.dupe(u8, "trk-gui: --tree was given twice\n"),
        error.UnknownArg => try gpa.print("trk-gui: unknown argument '{s}' (usage: trk-gui [--mode terminal|native] [--tree main|<path>] [--mouse])\n", .{bad}),
    } };
    const t = tree orelse {
        const root = discover.findRoot(gpa, io, Io.Dir.cwd()) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return .{ .fail = try gpa.print("trk: cannot locate the store: {s}\n", .{@errorName(e)}) },
        };
        return .{ .ok = .{ .gpa = gpa, .io = io, .dir = root.dir, .owned = root.owned } };
    };
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    var refusal: std.ArrayList(u8) = .empty;
    defer refusal.deinit(gpa);
    var trees = discover.Trees.init(gpa, io, cwd, &refusal) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Refused => return .{ .fail = try gpa.dupe(u8, refusal.items) },
    };
    defer trees.deinit();
    return openTree(gpa, io, &trees, cwd, t);
}

/// The tree-resolution half of `open`, given the repository's `Trees`
/// (separate so a test can hand-build one).
pub fn openTree(gpa: Allocator, io: Io, trees: *const discover.Trees, base: []const u8, tree: []const u8) !Opened {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msg: std.ArrayList(u8) = .empty;
    const dir = trees.open(arena, tree, base, &msg, false) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Refused, error.Unavailable => return .{ .fail = try gpa.dupe(u8, msg.items) },
    };
    return .{ .ok = .{ .gpa = gpa, .io = io, .dir = dir, .owned = true } };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// The keys the view tests press, as the decoders deliver them: named keys are chords; a typed character is
/// `prism.Keystroke.char`.
pub const keys = struct {
    const K = prism.Keystroke;
    pub const up = K.key(.arrow_up);
    pub const down = K.key(.arrow_down);
    pub const left = K.key(.arrow_left);
    pub const right = K.key(.arrow_right);
    pub const home = K.key(.home);
    pub const end = K.key(.end);
    pub const tab = K.key(.tab);
    pub const enter = K.key(.enter);
    pub const space = K.char(' ');
    pub const ctrl_c = K.with(.c, .{ .ctrl = true });
};

/// Deterministic fixture ids (valid 26-char ULIDs) and their frozen shorts.
pub const fx = struct {
    pub const arc = "01AAAAAAA0000000000000000A";
    pub const b = "01AAAAAAB0000000000000000B";
    pub const c = "01AAAAAAC0000000000000000C";
    pub const dec = "01AAAAAAD0000000000000000D";
    pub const done = "01AAAAAAE0000000000000000E";
};

pub const fixture_log =
    \\{"op":"add","id":"01AAAAAAA0000000000000000A","title":"Arc root","short":"01AAAAAAA","ts":1000}
    \\{"op":"arcDeclare","id":"01AAAAAAA0000000000000000A","declared":true,"ts":1001}
    \\{"op":"add","id":"01AAAAAAB0000000000000000B","title":"First task","body":"body of A","tags":["gui","x"],"short":"01AAAAAAB","ts":1002}
    \\{"op":"add","id":"01AAAAAAC0000000000000000C","title":"Second task","short":"01AAAAAAC","ts":1003}
    \\{"op":"in","task":"01AAAAAAB0000000000000000B","arc":"01AAAAAAA0000000000000000A","seq":1,"ts":1004}
    \\{"op":"in","task":"01AAAAAAC0000000000000000C","arc":"01AAAAAAA0000000000000000A","seq":2,"ts":1005}
    \\{"op":"dep","from":"01AAAAAAB0000000000000000B","to":"01AAAAAAC0000000000000000C","ts":1006}
    \\{"op":"setPriority","id":"01AAAAAAC0000000000000000C","priority":3,"ts":1007}
    \\{"op":"add","id":"01AAAAAAD0000000000000000D","title":"A decision","short":"01AAAAAAD","ts":1008}
    \\{"op":"decisionDeclare","id":"01AAAAAAD0000000000000000D","declared":true,"ts":1009}
    \\{"op":"raises","task":"01AAAAAAB0000000000000000B","decision":"01AAAAAAD0000000000000000D","ts":1009}
    \\{"op":"add","id":"01AAAAAAE0000000000000000E","title":"Finished","body":"finished work notes","short":"01AAAAAAE","ts":1010}
    \\{"op":"setState","id":"01AAAAAAE0000000000000000E","state":"done","ts":1011}
    \\
;

/// A tmpDir store seeded with `fixture_log`. Caller `cleanup`s.
pub fn fixtureStore(tmp: *testing.TmpDir) !Data {
    try tmp.dir.createDirPath(testing.io, ".tracker");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = fixture_log });
    return .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .owned = false };
}

/// Run write verbs against a fixture store (the GUI itself is read-only).
pub fn writeVerbs(tmp: *testing.TmpDir, argvs: []const []const []const u8) !void {
    var store = tracker.Store.open(testing.allocator, testing.io, tmp.dir);
    defer store.deinit();
    try store.load();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var warn: std.ArrayList(u8) = .empty;
    defer warn.deinit(testing.allocator);
    var c = trk_cli.Cli{ .gpa = testing.allocator, .io = testing.io, .store = &store, .dir = tmp.dir, .out = &out, .warn = &warn, .body_dash_reads_stdin = false };
    defer c.deinit();
    for (argvs) |argv| try c.dispatch(argv);
}

/// A surface's plain-text dump; caller frees.
pub fn dumpSurface(s: *const prism.Surface) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer w.deinit();
    try s.dumpPlain(&w.writer);
    return w.toOwnedSlice();
}

/// Render the tree under `root` into a `w`x`h` surface and dump it; caller frees. `relayout`
/// invalidates every node first (the scheduler only lays out dirty ones, so a clean tree would keep
/// its old size).
pub fn renderRoot(root: *prism.Control, w: u16, h: u16, relayout: bool) ![]u8 {
    var surface = try prism.Surface.init(testing.allocator, w, h);
    defer surface.deinit(testing.allocator);
    var sched = prism.Scheduler.init(root);
    if (relayout) sched.invalidateAll();
    _ = sched.frame(&surface, .{ .x = 0, .y = 0, .w = w, .h = h });
    return dumpSurface(&surface);
}

pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, hay, needle) != null;
}

/// Extra fixture events for the arc view, appended to `fixture_log`: a nested arc (in the arc root,
/// with one member), a standalone arc whose only live member is done (drained) and one more member
/// that is dropped (a test then runs `compact`, which graduates it).
pub const fx_arcs = struct {
    pub const nested = "01AAAAAAF0000000000000000F";
    pub const nested_member = "01AAAAAAG0000000000000000G";
    pub const drained = "01AAAAAAH0000000000000000H";
    pub const drained_done = "01AAAAAAI0000000000000000I";
    pub const gone = "01AAAAAAJ0000000000000000J";

    pub const log =
        \\{"op":"add","id":"01AAAAAAF0000000000000000F","title":"Nested arc","short":"01AAAAAAF","ts":1020}
        \\{"op":"arcDeclare","id":"01AAAAAAF0000000000000000F","declared":true,"ts":1021}
        \\{"op":"in","task":"01AAAAAAF0000000000000000F","arc":"01AAAAAAA0000000000000000A","seq":3,"ts":1022}
        \\{"op":"add","id":"01AAAAAAG0000000000000000G","title":"Nested member","short":"01AAAAAAG","ts":1023}
        \\{"op":"in","task":"01AAAAAAG0000000000000000G","arc":"01AAAAAAF0000000000000000F","seq":1,"ts":1024}
        \\{"op":"add","id":"01AAAAAAH0000000000000000H","title":"Drained arc","short":"01AAAAAAH","ts":1025}
        \\{"op":"arcDeclare","id":"01AAAAAAH0000000000000000H","declared":true,"ts":1026}
        \\{"op":"add","id":"01AAAAAAI0000000000000000I","title":"Finished member","short":"01AAAAAAI","ts":1027}
        \\{"op":"in","task":"01AAAAAAI0000000000000000I","arc":"01AAAAAAH0000000000000000H","seq":1,"ts":1028}
        \\{"op":"setState","id":"01AAAAAAI0000000000000000I","state":"done","ts":1029}
        \\{"op":"add","id":"01AAAAAAJ0000000000000000J","title":"Dropped member","short":"01AAAAAAJ","ts":1030}
        \\{"op":"in","task":"01AAAAAAJ0000000000000000J","arc":"01AAAAAAH0000000000000000H","seq":2,"ts":1031}
        \\{"op":"setState","id":"01AAAAAAJ0000000000000000J","state":"dropped","ts":1032}
        \\
    ;
};

/// `fixtureStore` plus `extra` event lines (`fx_arcs.log`, say).
pub fn fixtureStoreExtra(tmp: *testing.TmpDir, extra: []const u8) !Data {
    try tmp.dir.createDirPath(testing.io, ".tracker");
    const all = try std.mem.concat(testing.allocator, u8, &.{ fixture_log, extra });
    defer testing.allocator.free(all);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = all });
    return .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .owned = false };
}

test "tree --json nodes decode leniently; decision and arc facts are read when present" {
    const json =
        \\{"id":"01AAAAAAA0000000000000000A","short":"01AAAAAAA","title":"root","state":"open","arc":true,"progress":{"done":1,"total":2},"children":[
        \\ {"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"b","state":"open","via":"in","seq":1,"decision":true,"children":[
        \\   {"id":"01AAAAAAC0000000000000000C","short":"01AAAAAAC","title":"c","state":"open","children":[]},
        \\   {"id":7,"short":"x"}]},
        \\ {"id":"01AAAAAAC0000000000000000C","short":"01AAAAAAC","title":"c","state":"open","seen":true},
        \\ "not a node"]}
    ;
    const p = try std.json.parseFromSlice(TreeNode, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer p.deinit();
    const r = p.value;
    try testing.expectEqual(@as(usize, 2), r.children.len);
    try testing.expectEqual(@as(usize, 1), r.skipped); // "not a node"
    try testing.expectEqual(@as(usize, 1), r.children[0].skipped); // the id:7 child
    try testing.expectEqual(@as(usize, 2), r.skippedTotal());
    try testing.expect(r.children[1].seen);
    try testing.expect(r.arc and r.done == 1 and r.total == 2);
    try testing.expect(r.children[0].decision);
    try testing.expect(!r.children[1].decision); // absent: false
    try testing.expectError(error.MissingField, std.json.parseFromSlice(TreeNode, testing.allocator, "{\"id\":\"x\"}", .{ .ignore_unknown_fields = true, .allocate = .alloc_always }));
}

test "the forest of a store with a graduated member has its roots and facts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStoreExtra(&tmp, fx_arcs.log);
    try writeVerbs(&tmp, &.{&.{"compact"}});
    var fo = try d.forest();
    defer fo.deinit();
    const roots = fo.value().?.roots;
    try testing.expectEqual(@as(usize, 2), roots.len); // the arc root and the drained arc; the nested one hangs under its parent
    try testing.expectEqual(@as(usize, 0), fo.value().?.skippedTotal());
    try testing.expect(roots[0].arc and roots[1].arc);
    var nested: ?TreeNode = null;
    for (roots[0].children) |c| if (std.mem.eql(u8, c.id, fx_arcs.nested)) {
        nested = c;
    };
    try testing.expectEqualStrings("in", nested.?.via.?);
    try testing.expectEqual(@as(?i64, 3), nested.?.seq);
    try testing.expectEqualStrings(fx.arc, nested.?.parents[0]);
    for (roots) |r| if (std.mem.eql(u8, r.id, fx_arcs.drained)) {
        try testing.expect(r.drained);
        try testing.expectEqual(@as(usize, 1), r.compacted_count);
        try testing.expectEqual(@as(usize, 1), r.total);
    };
}

test "list --json decodes rows, edges and effective priority" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    var r = try d.list(&.{"--no-body"});
    defer r.deinit();
    const rows = r.value().?.tasks;
    try testing.expectEqual(@as(usize, 4), rows.len); // arc, two tasks, decision; done is hidden
    var b: ?Task = null;
    var arc: ?Task = null;
    var dec: ?Task = null;
    for (rows) |t| {
        if (std.mem.eql(u8, t.id, fx.b)) b = t;
        if (std.mem.eql(u8, t.id, fx.arc)) arc = t;
        if (std.mem.eql(u8, t.id, fx.dec)) dec = t;
    }
    try testing.expect(arc.?.arc);
    try testing.expect(dec.?.decision);
    try testing.expectEqualStrings("01AAAAAAB", b.?.short);
    try testing.expectEqualStrings("open", b.?.state);
    try testing.expect(b.?.priority == null);
    try testing.expectEqual(@as(i64, 100), b.?.effective_priority);
    try testing.expectEqual(@as(usize, 2), b.?.tags.len);
    try testing.expectEqualStrings("gui", b.?.tags[0]);
    try testing.expectEqual(@as(usize, 9), b.?.body_len.?);
    try testing.expectEqual(@as(usize, 1), b.?.prereqs.items.len);
    try testing.expectEqualStrings(fx.arc, b.?.arcs.items[0].id);
    // Provenance edges decode as bare ids (a decision row once broke the whole reply).
    try testing.expectEqual(@as(usize, 1), b.?.raises.items.len);
    try testing.expectEqualStrings(fx.dec, b.?.raises.items[0]);
    try testing.expectEqualStrings(fx.b, dec.?.raised_by.items[0]);
    try testing.expectEqualStrings("", r.warnings);
}

test "next --json carries seq and lifts a prereq to its waiter's rank" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    var r = try d.next(&.{});
    defer r.deinit();
    const rows = r.value().?.tasks;
    // B needs C, so only C is ready (decisions and the arc root are withheld).
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings(fx.c, rows[0].id);
    try testing.expectEqual(@as(?i64, 3), rows[0].priority);
    try testing.expectEqual(@as(i64, 3), rows[0].effective_priority);
    try testing.expectEqual(@as(?i64, 2), rows[0].seq);
}

test "show --json carries the body and edges; tree --json nests" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    var s = try d.show("01AAAAAAB");
    defer s.deinit();
    const t = s.value().?;
    try testing.expectEqualStrings("body of A", t.body);
    try testing.expectEqualStrings("01AAAAAAC", t.prereqs.items[0].short);
    var tr = try d.tree("01AAAAAAA");
    defer tr.deinit();
    const root = tr.value().?;
    try testing.expectEqualStrings("Arc root", root.title);
    try testing.expectEqual(@as(usize, 2), root.children.len);
}

test "a store that fails to load is an error from run, never a refusal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    test_load_failures = 1;
    defer test_load_failures = 0;
    try testing.expectError(error.StoreLoadFailed, d.run(&.{ "list", "--json" }));
    try testing.expectEqual(@as(usize, 0), test_load_failures);
    // The next query loads normally.
    var raw = try d.run(&.{ "list", "--json" });
    defer raw.deinit();
    try testing.expect(!raw.failed);
}

test "an out-of-memory out of dispatch is an error from run, never a refusal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var d = try fixtureStore(&tmp);
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        d.gpa = fa.allocator();
        if (d.run(&.{ "list", "--json" })) |r| {
            var raw = r;
            defer raw.deinit();
            // Never a refusal read out of a half-written reply.
            try testing.expect(!raw.failed);
            if (!fa.has_induced_failure) break; // fail_index beyond the run: done
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
        try testing.expect(i < 100_000);
    }
    try testing.expect(i > 0);
}

test "a refusing verb returns its text, not an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    var s = try d.show("01ZZZZ");
    defer s.deinit();
    try testing.expect(s.value() == null);
    try testing.expect(std.mem.find(u8, s.refusal().?, "01ZZZZ") != null);

    // Browse-only: a mutating verb is refused by the Cli itself.
    var raw = try d.run(&.{ "add", "nope" });
    defer raw.deinit();
    try testing.expect(raw.failed);
    try testing.expect(std.mem.find(u8, raw.out, "refusing") != null);
}

test "load warnings come back apart from the payload" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/config.json", .data = "{not json" });
    var r = try d.list(&.{"--no-body"});
    defer r.deinit();
    try testing.expect(r.value() != null);
    try testing.expect(std.mem.find(u8, r.warnings, "malformed") != null);
}

test "treeArg finds --tree anywhere and leaves --mode alone" {
    var bad: []const u8 = "";
    try testing.expect((try treeArg(&.{ "--mode", "native" }, &bad)) == null);
    try testing.expect((try treeArg(&.{"--mode=terminal"}, &bad)) == null);
    try testing.expectEqualStrings("main", (try treeArg(&.{ "--mode", "native", "--tree", "main" }, &bad)).?);
    try testing.expectEqualStrings("../wt", (try treeArg(&.{"--tree=../wt"}, &bad)).?);
    try testing.expectError(error.MissingValue, treeArg(&.{"--tree"}, &bad));
    try testing.expectError(error.MissingValue, treeArg(&.{ "--tree", "--mode" }, &bad));
    try testing.expectError(error.Twice, treeArg(&.{ "--tree", "main", "--tree=x" }, &bad));
    try testing.expectError(error.UnknownArg, treeArg(&.{ "--tre", "main" }, &bad));
    try testing.expectEqualStrings("--tre", bad);
    try testing.expectEqualStrings("main", (try treeArg(&.{ "--mouse", "--tree", "main" }, &bad)).?); // --mouse takes no value
    try testing.expect(mouseArg(&.{ "--tree", "main", "--mouse" }));
    try testing.expect(!mouseArg(&.{ "--tree", "main" })); // off by default
}

test "openTree resolves main through discover.Trees; a non-repo refuses" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".git");
    _ = try fixtureStore(&tmp);
    const z = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(z);
    var init_msg: std.ArrayList(u8) = .empty;
    defer init_msg.deinit(testing.allocator);
    var trees = try discover.Trees.init(testing.allocator, testing.io, z, &init_msg);
    defer trees.deinit();

    var o = try openTree(testing.allocator, testing.io, &trees, z, "main");
    defer o.deinit(testing.allocator);
    var r = try o.ok.list(&.{"--no-body"});
    defer r.deinit();
    try testing.expectEqual(@as(usize, 4), r.value().?.tasks.len);

    var bad = try openTree(testing.allocator, testing.io, &trees, z, "no-such-dir");
    defer bad.deinit(testing.allocator);
    try testing.expect(bad == .fail);
    try testing.expect(std.mem.find(u8, bad.fail, "refused") != null);

    var nogit = testing.tmpDir(.{});
    defer nogit.cleanup();
    const z2 = try nogit.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(z2);
    // No .git anywhere up to the fs root of a /tmp dir is not guaranteed; hand-build instead.
    var none: discover.Trees = .{ .gpa = testing.allocator, .io = testing.io, .main_root = null, .common_dir = null };
    var o2 = try openTree(testing.allocator, testing.io, &none, z2, "main");
    defer o2.deinit(testing.allocator);
    try testing.expect(o2 == .fail);
}

test "TaskList skips tombstone rows and counts them" {
    const json =
        \\[{"compacted":true,"id":"01AAAAAAE0000000000000000E","short":null,"title":"gone","was":"dropped","arcs":["01AAAAAAA0000000000000000A"]},
        \\ {"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"t","state":"open","arcs":[{"id":"01AAAAAAA0000000000000000A","short":"x","title":"a","state":"open"}]}]
    ;
    const p = try std.json.parseFromSlice(TaskList, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.value.tasks.len);
    try testing.expectEqual(@as(usize, 1), p.value.compacted);
}

test "list --all over a store with a compacted task still decodes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try fixtureStore(&tmp);
    try writeVerbs(&tmp, &.{ &.{ "state", "01AAAAAAE", "dropped" }, &.{"compact"} });
    var r = try d.list(&.{ "--all", "--no-body", "--word", "Finished" });
    defer r.deinit();
    try testing.expect(r.value() != null);
    try testing.expectEqual(@as(usize, 0), r.value().?.tasks.len);
    try testing.expectEqual(@as(usize, 1), r.value().?.compacted);
}

test "a row of the wrong shape is skipped and counted, the rest decode" {
    const json =
        \\[{"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"ok","state":"open","arcs":[{"id":"01AAAAAAA0000000000000000A","short":"x","title":"a","state":"open"}]},
        \\ {"id":"01AAAAAAC0000000000000000C","short":"01AAAAAAC","title":"bad tags","state":"open","tags":"not-a-list"},
        \\ 42,
        \\ {"compacted":true,"id":"01AAAAAAE0000000000000000E","short":null,"title":"gone","was":"dropped","arcs":[]},
        \\ {"id":"01AAAAAAD0000000000000000D","short":"01AAAAAAD","title":"next ok","state":"open"}]
    ;
    const p = try std.json.parseFromSlice(TaskList, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.value.tasks.len);
    try testing.expectEqualStrings("next ok", p.value.tasks[1].title);
    try testing.expectEqual(@as(usize, 1), p.value.compacted);
    try testing.expectEqual(@as(usize, 2), p.value.undecodable);
}

test "a malformed edge in show degrades that edge list, not the task" {
    const json =
        \\{"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"t","state":"open",
        \\ "prereqs":[{"id":"01AAAAAAC0000000000000000C","short":"01AAAAAAC","title":"c","state":"open"},{"id":7},"x"],
        \\ "raises":["01AAAAAAD0000000000000000D",{"id":"drifted"}],"dependents":[],"arcs":[]}
    ;
    const p = try std.json.parseFromSlice(Task, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.value.prereqs.items.len);
    try testing.expectEqual(@as(usize, 2), p.value.prereqs.skipped);
    try testing.expectEqual(@as(usize, 1), p.value.raises.items.len);
    try testing.expectEqual(@as(usize, 1), p.value.raises.skipped);
}
