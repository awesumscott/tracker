// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `trk mcp-serve` — trk as an MCP server: JSON-RPC 2.0, one message per line,
//! over stdio. An additional front end for agents; the CLI stays primary.
//!
//! Every tool is DERIVED from `Cli.verbs` (the table the CLI dispatches on) and
//! executes by building CLI argv from its typed arguments and handing it to
//! `Cli.dispatch` — the same code the CLI verb runs, never a reimplementation.
//! What that buys over a shell: no pipe to mask an exit, no shell to execute a
//! backtick in a body, named parameters where positionals could be swapped, and
//! a body edit that cannot be issued without its direction.
//!
//! TREE SELECTION. Claude Code starts one stdio server per session, and
//! subagents share it — so a lane working in a git worktree reaches a server
//! whose cwd is the main checkout. Every tool therefore takes a REQUIRED `tree`:
//! "main", or the path of one of this repository's linked worktrees. The store
//! is opened at exactly that tree's root (no walk-up, no fallback) and re-read
//! on every call. Worktree membership is checked from git's own on-disk
//! registration, both directions, with no git binary: `<tree>/.git` is a file
//! naming `<common-dir>/worktrees/<name>`, whose `gitdir` file names
//! `<tree>/.git` back. Anything else is refused.

const std = @import("std");
const Io = std.Io;
const tracker = @import("tracker");
const cli = @import("cli.zig");
const discover = @import("discover.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Cli = cli.Cli;
const writeJsonString = tracker.json_codec.writeJsonString;

/// Newest first; the first is what we answer a client that asks for anything
/// else. Nothing trk uses differs between them.
pub const protocol_versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };

pub const tree_param_desc =
    "Which checkout's store: \"main\" (the main checkout of the repository the server was started in) " ++
    "or the path of one of its linked git worktrees. Required — a write lands in exactly this tree.";

/// The most bytes one tools/call answer may put on the wire, its newline
/// included. Claude Code disconnects a stdio server that writes 16 MB without a
/// message boundary, and the reconnect does not restore the tools for the
/// session's other agents (01MAP81G1). This is measured on the finished line
/// (envelope and string escaping included), so the gap covers only how the
/// client counts: its log says ">16MB", and whether that is 16,000,000 or
/// 16 MiB is not established. This sits a fifth under the smaller.
pub const max_reply_bytes: usize = 12 * 1024 * 1024;

/// Arguments that make a reply smaller, in the order a refusal suggests them;
/// a tool is offered the ones it has.
pub const narrowing_params = [_][]const u8{
    "term",     "tag",    "state",   "arc",    "kind", "holder", "since", "op",
    "limit",    "offset", "no_body", "fields", "head", "tail",   "match", "count",
    "count_by", "unheld",
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    /// Which checkouts exist; the resolver is shared with the CLI's `--tree`.
    trees: discover.Trees,
    read_only: bool,
    /// The executable this server started from, recorded once (see
    /// `watchExecutable`); null turns the replaced-binary check off.
    exe: ?Exe = null,
    /// Set per tools/call: the recorded executable no longer matches the disk.
    exe_replaced: bool = false,

    pub const Exe = struct {
        /// The path recorded at startup, never re-resolved: on Linux a replaced
        /// binary's /proc/self/exe reads "<path> (deleted)", the wrong name.
        path: []u8,
        inode: Io.File.INode,
        size: u64,
        mtime: Io.Timestamp,
    };

    pub const replaced_note =
        "trk: note: this MCP server runs a trk build that has since been replaced on disk; " ++
        "reconnect the MCP client (/mcp) to load it\n";

    /// Record `path` as the executable to watch. `image` is the stat of the
    /// RUNNING image (an open handle on the executable), which is the baseline
    /// when given: an install landing between exec and now leaves the path
    /// naming a newer file, and the first call then notes it. Null takes the
    /// baseline from the path (tests). Best effort: if the path can't be
    /// statted the check stays off.
    pub fn watchExecutable(self: *Server, path: []const u8, image: ?Io.File.Stat) !void {
        const st = Io.Dir.cwd().statFile(self.io, path, .{}) catch return;
        const base = image orelse st;
        const copy = try self.gpa.dupe(u8, path);
        if (self.exe) |old| self.gpa.free(old.path);
        self.exe = .{ .path = copy, .inode = base.inode, .size = base.size, .mtime = base.mtime };
    }

    /// True when the watched path is gone or no longer the recorded file. Any
    /// other stat failure (permissions, I/O) is not evidence of a replace.
    fn executableReplaced(self: *Server) bool {
        const e = self.exe orelse return false;
        const st = Io.Dir.cwd().statFile(self.io, e.path, .{}) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => true,
            else => false,
        };
        return st.inode != e.inode or st.size != e.size or st.mtime.nanoseconds != e.mtime.nanoseconds;
    }

    /// Locate the repository enclosing `start` (an absolute path); a `.git`
    /// that cannot be understood is `error.Refused` with the reason in `msg`.
    pub fn init(gpa: Allocator, io: Io, start: []const u8, read_only: bool, msg: *std.ArrayList(u8)) error{ Refused, OutOfMemory }!Server {
        return .{ .gpa = gpa, .io = io, .trees = try discover.Trees.init(gpa, io, start, msg), .read_only = read_only };
    }

    pub fn deinit(self: *Server) void {
        if (self.exe) |e| self.gpa.free(e.path);
        self.trees.deinit();
        self.* = undefined;
    }

    /// Read messages until end of input, answering each request on its own line.
    pub fn serve(self: *Server, in: *Io.Reader, out: *Io.Writer) !void {
        var line: Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(self.gpa);
        while (true) {
            line.clearRetainingCapacity();
            _ = try in.streamDelimiterEnding(&line.writer, '\n');
            const at_eof = in.bufferedLen() == 0;
            if (!at_eof) in.toss(1); // the delimiter
            const msg = std.mem.trim(u8, line.written(), " \t\r");
            if (msg.len != 0) {
                resp.clearRetainingCapacity();
                try self.handle(msg, &resp);
                if (resp.items.len != 0) {
                    try out.writeAll(resp.items);
                    try out.writeAll("\n");
                    try out.flush();
                }
            }
            if (at_eof) {
                // `streamDelimiterEnding` leaves the buffer empty only at end of
                // stream; confirm there is truly nothing more coming.
                _ = in.peekByte() catch return;
            }
        }
    }

    /// Answer one JSON-RPC message into `resp` (left empty for a notification).
    pub fn handle(self: *Server, msg: []const u8, resp: *std.ArrayList(u8)) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const parsed = std.json.parseFromSliceLeaky(Value, arena, msg, .{}) catch
            return self.rpcError(resp, null, -32700, "Parse error");
        const obj = switch (parsed) {
            .object => |o| o,
            else => return self.rpcError(resp, null, -32600, "Invalid Request: expected one JSON object"),
        };
        const id = obj.get("id");
        const method = switch (obj.get("method") orelse Value.null) {
            .string => |s| s,
            else => {
                if (id == null) return;
                return self.rpcError(resp, id, -32600, "Invalid Request: no method");
            },
        };
        const req_id = id orelse return; // a notification: never answered

        const params: ?std.json.ObjectMap = if (obj.get("params")) |p| switch (p) {
            .object => |o| o,
            else => null,
        } else null;

        if (std.mem.eql(u8, method, "initialize")) {
            var version: []const u8 = protocol_versions[0];
            if (params) |p| if (p.get("protocolVersion")) |v| if (v == .string) {
                for (protocol_versions) |known| {
                    if (std.mem.eql(u8, known, v.string)) version = known;
                }
            };
            try self.resultOpen(resp, req_id);
            try resp.appendSlice(self.gpa, "{\"protocolVersion\":");
            try writeJsonString(resp, self.gpa, version);
            try resp.appendSlice(self.gpa, ",\"capabilities\":{\"tools\":{\"listChanged\":false}}," ++
                "\"serverInfo\":{\"name\":\"trk\",\"version\":\"0\"}}}");
        } else if (std.mem.eql(u8, method, "ping")) {
            try self.resultOpen(resp, req_id);
            try resp.appendSlice(self.gpa, "{}}");
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try self.resultOpen(resp, req_id);
            try self.writeToolList(resp);
            try resp.appendSlice(self.gpa, "}");
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const p = params orelse return self.rpcError(resp, req_id, -32602, "tools/call needs params");
            const name = switch (p.get("name") orelse Value.null) {
                .string => |s| s,
                else => return self.rpcError(resp, req_id, -32602, "tools/call needs a string name"),
            };
            const found = findTool(name) orelse {
                const m = try arena.print("Unknown tool: {s}", .{name});
                return self.rpcError(resp, req_id, -32602, m);
            };
            const args: ?std.json.ObjectMap = switch (p.get("arguments") orelse Value.null) {
                .object => |o| o,
                .null => null,
                else => return self.rpcError(resp, req_id, -32602, "tools/call arguments must be an object"),
            };
            self.exe_replaced = self.executableReplaced();
            try self.resultOpen(resp, req_id);
            try self.callTool(arena, found.verb, found.tool, args, resp);
            try resp.appendSlice(self.gpa, "}");
        } else {
            const m = try arena.print("Method not found: {s}", .{method});
            return self.rpcError(resp, req_id, -32601, m);
        }
    }

    fn resultOpen(self: *Server, resp: *std.ArrayList(u8), id: Value) !void {
        try resp.appendSlice(self.gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
        try self.writeId(resp, id);
        try resp.appendSlice(self.gpa, ",\"result\":");
    }

    fn rpcError(self: *Server, resp: *std.ArrayList(u8), id: ?Value, code: i32, message: []const u8) !void {
        try resp.appendSlice(self.gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
        try self.writeId(resp, id orelse .null);
        try resp.print(self.gpa, ",\"error\":{{\"code\":{d},\"message\":", .{code});
        try writeJsonString(resp, self.gpa, message);
        try resp.appendSlice(self.gpa, "}}");
    }

    fn writeId(self: *Server, resp: *std.ArrayList(u8), id: Value) !void {
        switch (id) {
            .integer => |n| try resp.print(self.gpa, "{d}", .{n}),
            .string => |s| try writeJsonString(resp, self.gpa, s),
            .number_string => |s| try resp.appendSlice(self.gpa, s),
            else => try resp.appendSlice(self.gpa, "null"),
        }
    }

    // ------------------------------------------------------------- tools/list

    fn writeToolList(self: *Server, resp: *std.ArrayList(u8)) !void {
        const gpa = self.gpa;
        try resp.appendSlice(gpa, "{\"tools\":[");
        var first = true;
        for (&Cli.verbs) |*v| {
            for (v.exposure.toolList()) |t| {
                if (!first) try resp.append(gpa, ',');
                first = false;
                try resp.appendSlice(gpa, "{\"name\":");
                try writeJsonString(resp, gpa, t.name);
                try resp.appendSlice(gpa, ",\"description\":");
                try writeJsonString(resp, gpa, v.text);
                try resp.appendSlice(gpa, ",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"tree\":{\"type\":\"string\",\"description\":");
                try writeJsonString(resp, gpa, tree_param_desc);
                try resp.append(gpa, '}');
                for (t.params) |prm| {
                    try resp.append(gpa, ',');
                    try writeJsonString(resp, gpa, prm.name);
                    try resp.append(gpa, ':');
                    try writeParamSchema(gpa, resp, prm);
                }
                try resp.appendSlice(gpa, "},\"required\":[\"tree\"");
                for (t.params) |prm| {
                    if (!prm.required) continue;
                    try resp.append(gpa, ',');
                    try writeJsonString(resp, gpa, prm.name);
                }
                try resp.print(gpa, "],\"additionalProperties\":false}},\"annotations\":{{\"readOnlyHint\":{}}}}}", .{
                    !Cli.isMutating(v, t.argv),
                });
            }
        }
        try resp.appendSlice(gpa, "]}");
    }

    // ------------------------------------------------------------- tools/call

    const ToolError = error{ OutOfMemory, WriteFailed };

    /// Validate `args`, build argv, open the tree's store and dispatch. A tool
    /// failure of any kind is a result with `isError: true` carrying the
    /// message, so the caller sees why — never a protocol error.
    fn callTool(
        self: *Server,
        arena: Allocator,
        verb: *const cli.Cli.Verb,
        tool: *const cli.Tool,
        args: ?std.json.ObjectMap,
        resp: *std.ArrayList(u8),
    ) !void {
        var msg: std.ArrayList(u8) = .empty; // tool-level refusal text, if any
        const argv = self.buildArgv(arena, verb, tool, args, &msg) catch |e| switch (e) {
            error.Refused => return self.toolResult(resp, "", msg.items, true),
            else => |x| return x,
        };
        const tree = switch ((if (args) |a| a.get("tree") else null) orelse Value.null) {
            .string => |s| s,
            else => return self.toolResult(resp, "", "trk: `tree` is required: \"main\" or a linked worktree path\n", true),
        };
        var dir = self.trees.open(arena, tree, self.trees.main_root orelse self.trees.common_dir orelse "", &msg, false) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Refused, error.Unavailable => return self.toolResult(resp, "", msg.items, true),
        };
        defer dir.close(self.io);
        const root: []const u8 = dir.realPathFileAlloc(self.io, ".", arena) catch tree;

        var store = tracker.Store.open(self.gpa, self.io, dir);
        defer store.deinit();
        store.load() catch |e| {
            if (e == error.LockResourcesExhausted) return self.toolResult(resp, "", cli.lock_resources_message, true);
            const m = try arena.print("trk: failed to load store at {s}: {s}\n", .{ root, @errorName(e) });
            return self.toolResult(resp, "", m, true);
        };

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        var warn: std.ArrayList(u8) = .empty;
        defer warn.deinit(self.gpa);
        try cli.appendLoadWarnings(self.gpa, &store, &warn);

        var c = Cli{
            .gpa = self.gpa,
            .io = self.io,
            .store = &store,
            .dir = dir,
            .out = &out,
            .warn = &warn,
            .read_only = self.read_only,
            .body_dash_reads_stdin = false,
        };
        defer c.deinit();

        var failed = false;
        c.dispatch(argv) catch |e| {
            failed = true;
            // A CliError already put its message in `out`; anything else did not.
            if (out.items.len == 0) try out.print(self.gpa, "trk: error: {s}\n", .{@errorName(e)});
        };
        // The one place a verb's output becomes a reply, so the one place it is
        // bounded. `resp` already holds the envelope; `}` and the newline follow.
        const mark = resp.items.len;
        try self.toolResult(resp, out.items, warn.items, failed);
        const wire = resp.items.len + 2;
        if (wire <= max_reply_bytes) return;
        resp.shrinkRetainingCapacity(mark);
        const ran = !failed and Cli.isMutating(verb, argv[1..]);
        return self.toolResult(resp, "", try oversizeMessage(arena, tool, out.items, wire, ran), true);
    }

    /// Why a reply was withheld and how to ask for less. Never a truncated
    /// answer: a cut-off search reads as "nothing found".
    pub fn oversizeMessage(arena: Allocator, tool: *const cli.Tool, out: []const u8, wire: usize, ran: bool) ![]const u8 {
        var m: std.ArrayList(u8) = .empty;
        const rows = countRows(out);
        try m.print(arena, "trk: reply refused: `{s}` answered {d} {s} ({d} bytes of output, {d} bytes as one JSON-RPC " ++
            "message) and mcp-serve sends at most {d} bytes per reply: a larger one makes the MCP client drop " ++
            "the server. Nothing was sent, so this is not an empty result.", .{
            tool.name, rows.n, @tagName(rows.unit), out.len, wire, max_reply_bytes,
        });
        if (ran) try m.appendSlice(arena, " The command itself COMPLETED and what it wrote stands: do not re-run it for its output.");
        var any = false;
        for (narrowing_params) |name| {
            if (findParam(tool, name) == null) continue;
            try m.appendSlice(arena, if (any) ", " else " Narrow the call with: ");
            try m.print(arena, "`{s}`", .{name});
            any = true;
        }
        // An optional lone `id` scopes a whole-store read (`tree`, `log`).
        if (findParam(tool, "id")) |p| if (!p.required and findParam(tool, "ids") == null) {
            try m.appendSlice(arena, if (any) ", `id`" else " Narrow the call with: `id`");
            any = true;
        };
        if (findParam(tool, "ids") != null) {
            try m.appendSlice(arena, if (any) ", fewer `ids`" else " Narrow the call with: fewer `ids`");
            any = true;
        }
        try m.appendSlice(arena, if (any) ". " else " This tool has no narrowing argument. ");
        try m.appendSlice(arena, "The trk CLI in a shell has no such bound.\n");
        return m.items;
    }

    /// `{"content":[{text: out}, {text: warnings}?],"isError":bool}`. A result
    /// with nothing to say still carries one (empty) text block.
    fn toolResult(self: *Server, resp: *std.ArrayList(u8), out: []const u8, extra: []const u8, is_error: bool) !void {
        const gpa = self.gpa;
        try resp.appendSlice(gpa, "{\"content\":[");
        var n: usize = 0;
        if (out.len != 0 or extra.len == 0) {
            try resp.appendSlice(gpa, "{\"type\":\"text\",\"text\":");
            try writeJsonString(resp, gpa, out);
            try resp.append(gpa, '}');
            n += 1;
        }
        if (extra.len != 0) {
            if (n != 0) try resp.append(gpa, ',');
            try resp.appendSlice(gpa, "{\"type\":\"text\",\"text\":");
            try writeJsonString(resp, gpa, extra);
            try resp.append(gpa, '}');
            n += 1;
        }
        if (self.exe_replaced) {
            if (n != 0) try resp.append(gpa, ',');
            try resp.appendSlice(gpa, "{\"type\":\"text\",\"text\":");
            try writeJsonString(resp, gpa, replaced_note);
            try resp.append(gpa, '}');
        }
        try resp.print(gpa, "],\"isError\":{}}}", .{is_error});
    }

    const refuse = discover.refuse;

    /// `[verb] ++ tool.argv ++ positionals ++ flags`, from typed arguments.
    fn buildArgv(
        self: *Server,
        arena: Allocator,
        verb: *const cli.Cli.Verb,
        tool: *const cli.Tool,
        args: ?std.json.ObjectMap,
        msg: *std.ArrayList(u8),
    ) error{ Refused, OutOfMemory }![]const []const u8 {
        _ = self;
        var positionals: std.ArrayList([]const u8) = .empty;
        var flags: std.ArrayList([]const u8) = .empty;

        if (args) |a| {
            var it = a.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "tree")) continue;
                if (findParam(tool, kv.key_ptr.*) == null)
                    return refuse(arena, msg, "{s}: unknown argument '{s}'", .{ tool.name, kv.key_ptr.* });
            }
        }

        for (tool.params) |prm| {
            const val = (if (args) |a| a.get(prm.name) else null) orelse Value.null;
            if (val == .null) {
                if (prm.required) return refuse(arena, msg, "{s}: missing required argument '{s}'", .{ tool.name, prm.name });
                continue;
            }
            switch (prm.kind) {
                .string, .choice => {
                    const sv = switch (val) {
                        .string => |s| s,
                        else => return refuse(arena, msg, "{s}: '{s}' must be a string", .{ tool.name, prm.name }),
                    };
                    if (prm.kind == .choice) {
                        for (prm.choices) |ch| {
                            if (std.mem.eql(u8, ch, sv)) break;
                        } else return refuse(arena, msg, "{s}: '{s}' is not one of the allowed values for '{s}'", .{ tool.name, sv, prm.name });
                    }
                    if (prm.flag) |f| {
                        try flags.appendSlice(arena, &.{ f, sv });
                    } else {
                        // The verb parsers read a leading `-` as a flag.
                        if (sv.len != 0 and sv[0] == '-')
                            return refuse(arena, msg, "{s}: '{s}' may not begin with '-' (the value would be parsed as a flag)", .{ tool.name, prm.name });
                        try positionals.append(arena, sv);
                    }
                },
                .integer => {
                    const n = switch (val) {
                        .integer => |n| n,
                        else => return refuse(arena, msg, "{s}: '{s}' must be an integer", .{ tool.name, prm.name }),
                    };
                    try flags.appendSlice(arena, &.{ prm.flag.?, try arena.print("{d}", .{n}) });
                },
                .boolean => {
                    const b = switch (val) {
                        .bool => |b| b,
                        else => return refuse(arena, msg, "{s}: '{s}' must be a boolean", .{ tool.name, prm.name }),
                    };
                    if (b) try flags.append(arena, prm.flag.?);
                },
                .string_list => {
                    const items = switch (val) {
                        .array => |arr| arr.items,
                        else => return refuse(arena, msg, "{s}: '{s}' must be an array of strings", .{ tool.name, prm.name }),
                    };
                    for (items) |item| switch (item) {
                        .string => |s| if (prm.flag) |f| {
                            try flags.appendSlice(arena, &.{ f, s });
                        } else {
                            // A positional list (state's `ids`).
                            if (s.len != 0 and s[0] == '-')
                                return refuse(arena, msg, "{s}: '{s}' items may not begin with '-' (the value would be parsed as a flag)", .{ tool.name, prm.name });
                            try positionals.append(arena, s);
                        },
                        else => return refuse(arena, msg, "{s}: '{s}' must be an array of strings", .{ tool.name, prm.name }),
                    };
                },
                .body_edit => {
                    const o = switch (val) {
                        .object => |o| o,
                        else => return refuse(arena, msg, "{s}: '{s}' must be an object {{direction, text}}", .{ tool.name, prm.name }),
                    };
                    var bit = o.iterator();
                    while (bit.next()) |kv| {
                        const k = kv.key_ptr.*;
                        if (!std.mem.eql(u8, k, "direction") and !std.mem.eql(u8, k, "text"))
                            return refuse(arena, msg, "{s}: '{s}' has unknown field '{s}'", .{ tool.name, prm.name, k });
                    }
                    const dir = switch (o.get("direction") orelse Value.null) {
                        .string => |s| s,
                        else => return refuse(arena, msg, "{s}: '{s}.direction' is required: \"append\" or \"replace\"", .{ tool.name, prm.name }),
                    };
                    const text = switch (o.get("text") orelse Value.null) {
                        .string => |s| s,
                        else => return refuse(arena, msg, "{s}: '{s}.text' is required (a string)", .{ tool.name, prm.name }),
                    };
                    const flag: []const u8 = if (std.mem.eql(u8, dir, "append"))
                        "--append-body"
                    else if (std.mem.eql(u8, dir, "replace"))
                        "--replace-body"
                    else
                        return refuse(arena, msg, "{s}: '{s}.direction' must be \"append\" or \"replace\"", .{ tool.name, prm.name });
                    try flags.appendSlice(arena, &.{ flag, text });
                },
            }
        }

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, verb.name);
        try argv.appendSlice(arena, tool.argv);
        try argv.appendSlice(arena, positionals.items);
        try argv.appendSlice(arena, flags.items);
        return argv.items;
    }
};

pub const Rows = struct { n: usize, unit: enum { rows, lines } };

/// What a refusal counts: the elements of a top-level JSON array (the row
/// verbs' output), otherwise the lines.
pub fn countRows(out: []const u8) Rows {
    const t = std.mem.trim(u8, out, " \t\r\n");
    if (t.len < 2 or t[0] != '[' or t[t.len - 1] != ']') {
        var n = std.mem.count(u8, out, "\n");
        if (out.len != 0 and out[out.len - 1] != '\n') n += 1;
        return .{ .n = n, .unit = .lines };
    }
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    var commas: usize = 0;
    var content = false;
    for (t) |ch| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '[', '{' => depth += 1,
            ']', '}' => depth -|= 1,
            ',' => if (depth == 1) {
                commas += 1;
            },
            ' ', '\t', '\r', '\n' => continue,
            else => {},
        }
        if (depth > 1 or (depth == 1 and ch != '[' and ch != ',')) content = true;
    }
    return .{ .n = if (content) commas + 1 else 0, .unit = .rows };
}

fn findParam(tool: *const cli.Tool, name: []const u8) ?*const cli.Param {
    for (tool.params) |*p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

pub const FoundTool = struct { verb: *const Cli.Verb, tool: *const cli.Tool };

pub fn findTool(name: []const u8) ?FoundTool {
    for (&Cli.verbs) |*v| {
        for (v.exposure.toolList()) |*t| {
            if (std.mem.eql(u8, t.name, name)) return .{ .verb = v, .tool = t };
        }
    }
    return null;
}

fn writeParamSchema(gpa: Allocator, resp: *std.ArrayList(u8), prm: cli.Param) !void {
    switch (prm.kind) {
        .string => try resp.appendSlice(gpa, "{\"type\":\"string\""),
        .integer => try resp.appendSlice(gpa, "{\"type\":\"integer\""),
        .boolean => try resp.appendSlice(gpa, "{\"type\":\"boolean\""),
        .string_list => try resp.appendSlice(gpa, "{\"type\":\"array\",\"items\":{\"type\":\"string\"}"),
        .choice => {
            try resp.appendSlice(gpa, "{\"type\":\"string\",\"enum\":[");
            for (prm.choices, 0..) |ch, i| {
                if (i != 0) try resp.append(gpa, ',');
                try writeJsonString(resp, gpa, ch);
            }
            try resp.append(gpa, ']');
        },
        .body_edit => try resp.appendSlice(gpa, "{\"type\":\"object\",\"properties\":{" ++
            "\"direction\":{\"type\":\"string\",\"enum\":[\"append\",\"replace\"]}," ++
            "\"text\":{\"type\":\"string\"}},\"required\":[\"direction\",\"text\"],\"additionalProperties\":false"),
    }
    try resp.appendSlice(gpa, ",\"description\":");
    try writeJsonString(resp, gpa, prm.desc);
    try resp.append(gpa, '}');
}
