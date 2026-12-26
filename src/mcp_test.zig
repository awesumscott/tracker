// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! MCP front-end tests: the JSON-RPC protocol, the tool list derived from
//! `Cli.verbs`, argument validation, tree selection against real git
//! worktrees, and tool calls landing in the named tree's store. Every repo here
//! is a tmpDir with its own `.git` — without one, repo discovery would climb
//! into the enclosing checkout.

const std = @import("std");
const testing = std.testing;
const tracker = @import("tracker");
const cli = @import("cli.zig");
const mcp = @import("mcp.zig");
const select = @import("select.zig");
const discover = @import("discover.zig");
const support = @import("test_support");

const Value = std.json.Value;
const io = testing.io;
const gpa = testing.allocator;

/// A tmpDir git repository with an initialized store, and a server started in it.
const Repo = struct {
    tmp: testing.TmpDir,
    root: []u8,
    server: mcp.Server,

    fn init(opts: struct { real_git: bool = false, read_only: bool = false }) !Repo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        if (opts.real_git) {
            try support.gitInit(gpa, tmp.dir);
        } else {
            try tmp.dir.createDirPath(io, ".git");
        }
        try tmp.dir.createDirPath(io, ".tracker");
        const z = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(z);
        const root = try gpa.dupe(u8, z);
        errdefer gpa.free(root);
        var init_msg: std.ArrayList(u8) = .empty;
        defer init_msg.deinit(gpa);
        return .{ .tmp = tmp, .root = root, .server = try mcp.Server.init(gpa, io, root, opts.read_only, &init_msg) };
    }

    fn deinit(self: *Repo) void {
        self.server.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    /// Send one message; return the parsed response (null for no response).
    fn send(self: *Repo, msg: []const u8) !?std.json.Parsed(Value) {
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(gpa);
        try self.server.handle(msg, &resp);
        if (resp.items.len == 0) return null;
        return try std.json.parseFromSlice(Value, gpa, resp.items, .{});
    }

    /// `tools/call` `name` with `args_json` (an object literal's inside).
    fn call(self: *Repo, name: []const u8, args_json: []const u8) !Call {
        const msg = try gpa.print(
            \\{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{{"name":"{s}","arguments":{{{s}}}}}}}
        , .{ name, args_json });
        defer gpa.free(msg);
        const parsed = (try self.send(msg)).?;
        return .{ .parsed = parsed };
    }
};

const Call = struct {
    parsed: std.json.Parsed(Value),

    fn deinit(self: *Call) void {
        self.parsed.deinit();
    }
    fn result(self: *Call) std.json.ObjectMap {
        return self.parsed.value.object.get("result").?.object;
    }
    fn isError(self: *Call) bool {
        return self.result().get("isError").?.bool;
    }
    /// The first content block's text.
    fn text(self: *Call) []const u8 {
        return self.result().get("content").?.array.items[0].object.get("text").?.string;
    }
    /// Every content block's text, joined.
    fn allText(self: *Call, buf: *std.ArrayList(u8)) ![]const u8 {
        for (self.result().get("content").?.array.items) |c| try buf.appendSlice(gpa, c.object.get("text").?.string);
        return buf.items;
    }
};

/// Load the store rooted at `dir` and return how many tasks it holds.
fn taskCount(dir: std.Io.Dir) !usize {
    var s = tracker.Store.open(gpa, io, dir);
    defer s.deinit();
    try s.load();
    return s.tasks.count();
}

// ------------------------------------------------------------------ protocol

test "initialize: echoes a known protocol version, answers an unknown one with the newest" {
    var r = try Repo.init(.{});
    defer r.deinit();
    {
        var p = (try r.send(
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}
        )).?;
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        try testing.expectEqualStrings("2024-11-05", res.get("protocolVersion").?.string);
        try testing.expect(res.get("capabilities").?.object.get("tools") != null);
        try testing.expectEqualStrings("trk", res.get("serverInfo").?.object.get("name").?.string);
        try testing.expectEqual(@as(i64, 1), p.value.object.get("id").?.integer);
    }
    {
        var p = (try r.send(
            \\{"jsonrpc":"2.0","id":"s-1","method":"initialize","params":{"protocolVersion":"1999-01-01"}}
        )).?;
        defer p.deinit();
        try testing.expectEqualStrings(mcp.protocol_versions[0], p.value.object.get("result").?.object.get("protocolVersion").?.string);
        try testing.expectEqualStrings("s-1", p.value.object.get("id").?.string);
    }
}

test "protocol: notifications get no answer; bad input gets JSON-RPC errors" {
    var r = try Repo.init(.{});
    defer r.deinit();
    try testing.expect((try r.send(
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    )) == null);
    try testing.expect((try r.send(
        \\{"jsonrpc":"2.0","method":"no/such"}
    )) == null);

    const cases = [_]struct { msg: []const u8, code: i64 }{
        .{ .msg = "not json", .code = -32700 },
        .{ .msg = "[1,2]", .code = -32600 },
        .{ .msg = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"no/such\"}", .code = -32601 },
        .{ .msg = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"frobnicate\"}}", .code = -32602 },
        .{ .msg = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"init\",\"arguments\":{}}}", .code = -32602 },
    };
    for (cases) |c| {
        var p = (try r.send(c.msg)).?;
        defer p.deinit();
        try testing.expectEqual(c.code, p.value.object.get("error").?.object.get("code").?.integer);
    }

    var p = (try r.send(
        \\{"jsonrpc":"2.0","id":6,"method":"ping"}
    )).?;
    defer p.deinit();
    try testing.expect(p.value.object.get("result").?.object.count() == 0);
}

test "serve: one answer line per request, notifications skipped, final line needs no newline" {
    var r = try Repo.init(.{});
    defer r.deinit();
    const input =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\
        \\{"jsonrpc":"2.0","id":2,"method":"ping"}
    ;
    var in = std.Io.Reader.fixed(input);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try r.server.serve(&in, &out.writer);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    var ids: [2]i64 = undefined;
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const p = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer p.deinit();
        ids[n] = p.value.object.get("id").?.integer;
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(@as(i64, 1), ids[0]);
    try testing.expectEqual(@as(i64, 2), ids[1]);
}

// ------------------------------------------------------------------ tool list

test "mcp-serve help names every CLI-only verb, generated from the verb table" {
    var help: []const u8 = "";
    for (cli.Cli.verbs) |v| if (std.mem.eql(u8, v.name, "mcp-serve")) {
        help = v.text;
    };
    try testing.expect(std.mem.find(u8, help, "@cli-only-verbs@") == null);
    var n: usize = 0;
    for (cli.Cli.verbs) |v| switch (v.exposure) {
        .cli_only => |why| {
            n += 1;
            try testing.expect(why.len != 0);
            try testing.expect(std.mem.find(u8, help, v.name) != null);
        },
        .tools => |t| try testing.expect(t.len != 0),
    };
    try testing.expectEqual(@as(usize, 8), n);
}

test "tools/list: one tool per exposed verb, all requiring tree, readOnlyHint from the verb" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var p = (try r.send(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list"}
    )).?;
    defer p.deinit();
    const tools = p.value.object.get("result").?.object.get("tools").?.array.items;

    var expected: usize = 0;
    for (cli.Cli.verbs) |v| expected += v.exposure.toolList().len;
    try testing.expectEqual(expected, tools.len);

    for (tools) |t| {
        const name = t.object.get("name").?.string;
        for (cli.Cli.verbs) |v| {
            if (v.exposure == .cli_only) try testing.expect(!std.mem.eql(u8, name, v.name));
        }
        const schema = t.object.get("inputSchema").?.object;
        try testing.expect(schema.get("properties").?.object.get("tree") != null);
        try testing.expectEqualStrings("tree", schema.get("required").?.array.items[0].string);
        try testing.expect(!schema.get("additionalProperties").?.bool);
        const ro = t.object.get("annotations").?.object.get("readOnlyHint").?.bool;
        const want_ro = for ([_][]const u8{ "next", "list", "tree", "show", "log", "stale", "lint", "provenance", "version", "tombstones", "doc_list", "doc_resolve" }) |rn| {
            if (std.mem.eql(u8, rn, name)) break true;
        } else false;
        try testing.expectEqual(want_ro, ro);
    }
}

test "tool specs stay in lockstep with the verbs they call" {
    var names = std.StringHashMap(void).init(gpa);
    defer names.deinit();
    for (cli.Cli.verbs) |v| {
        for (v.exposure.toolList()) |t| {
            try testing.expect(!(try names.getOrPut(t.name)).found_existing);
            var seen_optional_positional = false;
            // A positional LIST (state's `ids`) is allowed only as the
            // second-to-last positional with a required one after it: it
            // compacts into argv, so the state it precedes keeps its slot.
            var npos: usize = 0;
            for (t.params) |prm| {
                if (prm.flag == null and prm.kind != .body_edit) npos += 1;
            }
            var pos_seen: usize = 0;
            var prev_list = false;
            for (t.params) |prm| {
                try testing.expect(!std.mem.eql(u8, prm.name, "tree"));
                // A renamed or removed flag must not leave a stale tool behind.
                if (prm.flag) |f| {
                    if (!support.hasFlagToken(v.text, f)) {
                        std.debug.print("tool {s}: flag {s} not in `trk {s} --help`\n", .{ t.name, f, v.name });
                        return error.FlagMissingFromHelp;
                    }
                } else if (prm.kind != .body_edit) {
                    // Positionals fill in order, so a required one may not follow an
                    // optional one (except directly after a positional list).
                    const is_list = prm.kind == .string_list;
                    pos_seen += 1;
                    if (is_list) {
                        try testing.expect(!prm.required);
                        try testing.expect(pos_seen + 1 == npos);
                    }
                    if (prm.required) try testing.expect(prev_list or !seen_optional_positional) else seen_optional_positional = true;
                    try testing.expect(prm.kind == .string or prm.kind == .choice or is_list);
                    prev_list = is_list;
                }
                // A string_list may go flagless only as the positional list above.
                if (prm.kind == .integer or prm.kind == .boolean)
                    try testing.expect(prm.flag != null);
                // A tool with a required param cannot be dispatched bare by
                // `every optional choice value is accepted` below; its choices
                // (the `state` selector) must at least be real states.
                if (prm.kind == .choice and prm.required)
                    for (prm.choices) |ch| try testing.expect(tracker.State.fromString(ch) != null);
            }
        }
    }
}

test "every optional choice value is accepted by its verb" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var a = try r.call("add", "\"tree\":\"main\",\"title\":\"one\"");
    a.deinit();
    for (cli.Cli.verbs) |v| {
        if (v.mutates) continue;
        for (v.exposure.toolList()) |t| {
            var bare = true;
            for (t.params) |prm| {
                if (prm.required) bare = false;
            }
            if (!bare) continue;
            for (t.params) |prm| {
                if (prm.kind != .choice) continue;
                for (prm.choices) |ch| {
                    const args = try gpa.print("\"tree\":\"main\",\"{s}\":\"{s}\"", .{ prm.name, ch });
                    defer gpa.free(args);
                    var res = try r.call(t.name, args);
                    defer res.deinit();
                    if (res.isError()) std.debug.print("{s} {s}={s}: {s}\n", .{ t.name, prm.name, ch, res.text() });
                    try testing.expect(!res.isError());
                }
            }
        }
    }
}

// ------------------------------------------------------------------ tool calls

test "tools/call: add, lease, show and next run the CLI verbs against the main tree" {
    var r = try Repo.init(.{});
    defer r.deinit();

    var add = try r.call("add",
        \\"tree":"main","title":"shell `whoami` $(id) stays text","body":"--help is data here","arc":true
    );
    defer add.deinit();
    try testing.expect(!add.isError());
    const id = std.mem.trimEnd(u8, add.text(), "\n");
    try testing.expectEqual(@as(usize, 26), id.len);
    const id_json = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\"", .{id});
    defer gpa.free(id_json);

    {
        // The old habit: no holder. Refused, naming `submitted`.
        const a = try gpa.print("{s},\"state\":\"claimed\"", .{id_json});
        defer gpa.free(a);
        var c = try r.call("state", a);
        defer c.deinit();
        try testing.expect(c.isError());
        try testing.expect(std.mem.find(u8, c.text(), "submitted") != null);
    }
    {
        const a = try gpa.print("{s},\"state\":\"claimed\",\"holder\":\"lane-1\"", .{id_json});
        defer gpa.free(a);
        var c = try r.call("state", a);
        defer c.deinit();
        try testing.expect(!c.isError());
    }
    {
        var c = try r.call("show", id_json);
        defer c.deinit();
        try testing.expect(!c.isError());
        const shown = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer shown.deinit();
        const o = shown.value.object;
        try testing.expectEqualStrings("shell `whoami` $(id) stays text", o.get("title").?.string);
        try testing.expectEqualStrings("--help is data here", o.get("body").?.string);
        try testing.expectEqualStrings("claimed", o.get("state").?.string);
        try testing.expectEqualStrings("lane-1", o.get("holder").?.string);
    }
    {
        var c = try r.call("next",
            \\"tree":"main"
        );
        defer c.deinit();
        const ready = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer ready.deinit();
        try testing.expectEqual(@as(usize, 0), ready.value.array.items.len); // leased
    }
    {
        var c = try r.call("log", id_json);
        defer c.deinit();
        const events = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer events.deinit();
        try testing.expect(events.value.array.items.len >= 2);
    }
}

test "tools/call: state takes an ids array, all-or-nothing, beside the single id param" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var got: [3][]u8 = undefined;
    for (&got, 0..) |*slot, n| {
        const a = try gpa.print("\"tree\":\"main\",\"title\":\"t{d}\",\"arc\":true", .{n});
        defer gpa.free(a);
        var add = try r.call("add", a);
        defer add.deinit();
        slot.* = try gpa.dupe(u8, std.mem.trimEnd(u8, add.text(), "\n"));
    }
    defer for (got) |g| gpa.free(g);

    // Lease the middle one so a claim batch over all three must be refused whole.
    {
        const a = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"state\":\"claimed\",\"holder\":\"x\"", .{got[1]});
        defer gpa.free(a);
        var c = try r.call("state", a);
        defer c.deinit();
        try testing.expect(!c.isError());
    }
    {
        const a = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\",\"{s}\",\"{s}\"],\"state\":\"claimed\",\"holder\":\"y\"", .{ got[0], got[1], got[2] });
        defer gpa.free(a);
        var c = try r.call("state", a);
        defer c.deinit();
        try testing.expect(c.isError());
        try testing.expect(std.mem.find(u8, c.text(), "nothing written") != null);
    }
    {
        const a = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"ids\":[\"{s}\"],\"state\":\"submitted\"", .{ got[0], got[2] });
        defer gpa.free(a);
        var c = try r.call("state", a);
        defer c.deinit();
        try testing.expect(!c.isError());
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, c.text(), " -> submitted"));
    }
    {
        var c = try r.call("state", "\"tree\":\"main\",\"ids\":[\"--help\"],\"state\":\"done\"");
        defer c.deinit();
        try testing.expect(c.isError());
        try testing.expect(std.mem.find(u8, c.text(), "may not begin with '-'") != null);
    }
}

test "tools/call: arguments are validated before anything runs" {
    var r = try Repo.init(.{});
    defer r.deinit();
    const cases = [_]struct { tool: []const u8, args: []const u8, says: []const u8 }{
        .{ .tool = "list", .args = "", .says = "`tree` is required" },
        .{ .tool = "add", .args = "\"tree\":\"main\"", .says = "missing required argument 'title'" },
        .{ .tool = "add", .args = "\"tree\":\"main\",\"title\":\"t\",\"tags\":[\"x\"]", .says = "unknown argument 'tags'" },
        .{ .tool = "add", .args = "\"tree\":\"main\",\"title\":\"t\",\"priority\":\"5\"", .says = "'priority' must be an integer" },
        .{ .tool = "add", .args = "\"tree\":\"main\",\"title\":\"-v\"", .says = "may not begin with '-'" },
        .{ .tool = "add", .args = "\"tree\":\"main\",\"title\":\"t\",\"tag\":\"x\"", .says = "must be an array of strings" },
        .{ .tool = "state", .args = "\"tree\":\"main\",\"id\":\"x\",\"state\":\"archived\"", .says = "not one of the allowed values" },
        .{ .tool = "edit", .args = "\"tree\":\"main\",\"id\":\"x\",\"body\":{\"text\":\"t\"}", .says = "'body.direction' is required" },
        .{ .tool = "edit", .args = "\"tree\":\"main\",\"id\":\"x\",\"body\":{\"direction\":\"prepend\",\"text\":\"t\"}", .says = "must be \"append\" or \"replace\"" },
    };
    for (cases) |cs| {
        var c = try r.call(cs.tool, cs.args);
        defer c.deinit();
        try testing.expect(c.isError());
        if (std.mem.find(u8, c.text(), cs.says) == null) {
            std.debug.print("{s} {s}: got {s}\n", .{ cs.tool, cs.args, c.text() });
            return error.WrongMessage;
        }
    }
    try testing.expectEqual(@as(usize, 0), try taskCount(r.tmp.dir));
}

test "tools/call: an appended body keeps a body that lives only in the snapshot" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var add = try r.call("add",
        \\"tree":"main","title":"t","body":"first paragraph","arc":true
    );
    defer add.deinit();
    const id = std.mem.trimEnd(u8, add.text(), "\n");
    const id_json = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\"", .{id});
    defer gpa.free(id_json);

    var compact = try r.call("compact",
        \\"tree":"main"
    );
    defer compact.deinit();
    try testing.expect(!compact.isError());

    const a = try gpa.print("{s},\"body\":{{\"direction\":\"append\",\"text\":\"-\"}}", .{id_json});
    defer gpa.free(a);
    var edit = try r.call("edit", a);
    defer edit.deinit();
    try testing.expect(!edit.isError());

    var show = try r.call("show", id_json);
    defer show.deinit();
    const shown = try std.json.parseFromSlice(Value, gpa, show.text(), .{});
    defer shown.deinit();
    // The snapshot body survives, and "-" is text — never a stdin read.
    try testing.expectEqualStrings("first paragraph\n\n-", shown.value.object.get("body").?.string);
}

test "tools/call: rule stamp reaches a compacted decision by short prefix and by full id (01M8PTMDS)" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var ids: [2][]u8 = undefined;
    for (&ids) |*slot| {
        var dec = try r.call("decision",
            \\"tree":"main","question":"q?"
        );
        defer dec.deinit();
        try testing.expect(!dec.isError());
        // `decision` prints the full id first; keep it.
        const line = std.mem.trimEnd(u8, dec.text(), "\n");
        slot.* = try gpa.dupe(u8, line[0..26]);
    }
    defer for (ids) |id| gpa.free(id);
    for (ids) |id| {
        const ruled = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"text\":\"yes\"", .{id});
        defer gpa.free(ruled);
        var rule = try r.call("rule", ruled);
        defer rule.deinit();
        try testing.expect(!rule.isError());
    }
    // Graduate both (ruling set them done), then collect them.
    var arch = try r.call("archive",
        \\"tree":"main"
    );
    defer arch.deinit();
    if (arch.isError()) std.debug.print("archive: {s}\n", .{arch.text()});
    try testing.expect(!arch.isError());
    var compact = try r.call("compact",
        \\"tree":"main"
    );
    defer compact.deinit();
    try testing.expect(!compact.isError());

    // One by its short prefix, one by its full id: both forms Enix saw refused.
    const names = [_][]const u8{ ids[0][0..9], ids[1] };
    for (names) |name| {
        const a = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"stamp\":true,\"by\":\"scott\"", .{name});
        defer gpa.free(a);
        var stamp = try r.call("rule", a);
        defer stamp.deinit();
        if (stamp.isError() or std.mem.find(u8, stamp.text(), "compacted record stamped by scott") == null) {
            std.debug.print("stamp {s}: {s}\n", .{ name, stamp.text() });
            return error.StampRefused;
        }
        // A recorded `by` is never rewritten, over MCP as on the CLI.
        var again = try r.call("rule", a);
        defer again.deinit();
        try testing.expect(again.isError());
        try testing.expect(std.mem.find(u8, again.text(), "already records by=scott") != null);
    }
}

test "tools/call: TRK_READONLY refuses writing tools and still serves reads" {
    var r = try Repo.init(.{ .read_only = true });
    defer r.deinit();
    var add = try r.call("add",
        \\"tree":"main","title":"t"
    );
    defer add.deinit();
    try testing.expect(add.isError());
    try testing.expect(std.mem.find(u8, add.text(), "TRK_READONLY") != null);
    var list = try r.call("list",
        \\"tree":"main"
    );
    defer list.deinit();
    try testing.expect(!list.isError());
    try testing.expectEqual(@as(usize, 0), try taskCount(r.tmp.dir));
}

// ------------------------------------------------------------------ trees

test "tree: a linked worktree's writes land in its own store; anything else is refused" {
    var r = try Repo.init(.{ .real_git = true });
    defer r.deinit();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "x" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "add", "README" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "commit", "-q", "-m", "base" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/lane-1" });
    try r.tmp.dir.createDirPath(io, "wt/lane-1/.tracker");
    try r.tmp.dir.createDirPath(io, "wt/lane-2");
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/no-store" });

    const wt_abs = try std.Io.Dir.path.join(gpa, &.{ r.root, "wt", "lane-1" });
    defer gpa.free(wt_abs);

    // Absolute and main-relative spellings both name the worktree.
    for ([_][]const u8{ wt_abs, "wt/lane-1" }) |tree| {
        const a = try gpa.print("\"tree\":{f},\"title\":\"lane work\",\"arc\":true", .{std.json.fmt(tree, .{})});
        defer gpa.free(a);
        var c = try r.call("add", a);
        defer c.deinit();
        try testing.expect(!c.isError());
    }
    var wt_dir = try r.tmp.dir.openDir(io, "wt/lane-1", .{});
    defer wt_dir.close(io);
    try testing.expectEqual(@as(usize, 2), try taskCount(wt_dir));
    try testing.expectEqual(@as(usize, 0), try taskCount(r.tmp.dir)); // main untouched

    // A separate repository, a plain directory, a missing path, and a forged
    // `.git` file claiming this repo's registration all refused.
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try support.runGit(gpa, other.dir, &.{ "git", "init", "-q" });
    const other_abs = try other.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(other_abs);

    try r.tmp.dir.createDirPath(io, "wt/forged/.tracker");
    const forged_gitdir = try gpa.print("gitdir: {s}/.git/worktrees/lane-1\n", .{r.root});
    defer gpa.free(forged_gitdir);
    try r.tmp.dir.writeFile(io, .{ .sub_path = "wt/forged/.git", .data = forged_gitdir });

    const refusals = [_]struct { tree: []const u8, says: []const u8 }{
        .{ .tree = other_abs, .says = "separate repository" },
        .{ .tree = "wt/lane-2", .says = "it has no .git" },
        .{ .tree = "wt/nope", .says = "no such directory" },
        .{ .tree = "wt/forged", .says = "registers that worktree at a different path" },
        .{ .tree = "wt/no-store", .says = "has no store" },
    };
    for (refusals) |ref| {
        const a = try gpa.print("\"tree\":{f}", .{std.json.fmt(ref.tree, .{})});
        defer gpa.free(a);
        var c = try r.call("list", a);
        defer c.deinit();
        try testing.expect(c.isError());
        if (std.mem.find(u8, c.text(), ref.says) == null) {
            std.debug.print("tree {s}: got {s}\n", .{ ref.tree, c.text() });
            return error.WrongMessage;
        }
    }
}

test "tree: a server started inside a linked worktree still resolves \"main\" to the main checkout" {
    var r = try Repo.init(.{ .real_git = true });
    defer r.deinit();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "x" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "add", "README" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "commit", "-q", "-m", "base" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/lane-1" });

    const wt_abs = try std.Io.Dir.path.join(gpa, &.{ r.root, "wt", "lane-1" });
    defer gpa.free(wt_abs);
    var init_msg: std.ArrayList(u8) = .empty;
    defer init_msg.deinit(gpa);
    var s = try mcp.Server.init(gpa, io, wt_abs, false, &init_msg);
    defer s.deinit();
    try testing.expectEqualStrings(r.root, s.trees.main_root.?);
}

// MCP's relative `tree` paths are relative to the MAIN checkout, even when the
// server was started inside a linked worktree (the CLI's `--tree` is cwd-relative
// instead). Passing the cwd as the base would flip both results below.
test "tree: a server started inside a linked worktree resolves relative paths against main" {
    var r = try Repo.init(.{ .real_git = true });
    defer r.deinit();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "x" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "add", "README" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "commit", "-q", "-m", "base" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/lane-1" });
    try r.tmp.dir.createDirPath(io, "wt/lane-1/.tracker");

    const wt_abs = try std.Io.Dir.path.join(gpa, &.{ r.root, "wt", "lane-1" });
    defer gpa.free(wt_abs);
    var init_msg: std.ArrayList(u8) = .empty;
    defer init_msg.deinit(gpa);
    var s = try mcp.Server.init(gpa, io, wt_abs, false, &init_msg);
    defer s.deinit();

    const trees = [_]struct { tree: []const u8, title: []const u8 }{
        .{ .tree = ".", .title = "to main" }, // main's own root, not the lane's
        .{ .tree = "wt/lane-1", .title = "to lane" }, // main-relative spelling of the lane
    };
    for (trees) |t| {
        const msg = try gpa.print(
            \\{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{{"name":"add","arguments":{{"tree":"{s}","title":"{s}","arc":true}}}}}}
        , .{ t.tree, t.title });
        defer gpa.free(msg);
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(gpa);
        try s.handle(msg, &resp);
        var c: Call = .{ .parsed = try std.json.parseFromSlice(Value, gpa, resp.items, .{}) };
        defer c.deinit();
        if (c.isError()) std.debug.print("tree {s}: {s}\n", .{ t.tree, c.text() });
        try testing.expect(!c.isError());
    }
    var wt_dir = try r.tmp.dir.openDir(io, "wt/lane-1", .{});
    defer wt_dir.close(io);
    try testing.expectEqual(@as(usize, 1), try taskCount(r.tmp.dir));
    try testing.expectEqual(@as(usize, 1), try taskCount(wt_dir));

    // The cwd-relative spelling of the lane is NOT a tree here.
    const bad =
        \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"list","arguments":{"tree":"../lane-1"}}}
    ;
    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    try s.handle(bad, &resp);
    var c: Call = .{ .parsed = try std.json.parseFromSlice(Value, gpa, resp.items, .{}) };
    defer c.deinit();
    try testing.expect(c.isError());
}

// The CLI's `add` takes its title from the first BARE token so a misspelled
// leading flag gets blamed instead of the title (01M1FMMFZ). That scan is safe
// to make unconditional only because MCP refuses a dash-leading positional at
// the boundary, where the message can say what actually happened — a typed
// `title` is data, and "unknown flag" would be a lie about it. This arm is what
// keeps the two halves of that argument from drifting apart.
test "tools/call: a dash-leading title is refused at the boundary, never reparsed as a flag (01M1FMMFZ)" {
    var r = try Repo.init(.{});
    defer r.deinit();

    var add = try r.call("add",
        \\"tree":"main","title":"--tags=a,b is a title here","arc":true
    );
    defer add.deinit();
    try testing.expect(add.isError());
    try testing.expect(std.mem.find(u8, add.text(), "may not begin with '-'") != null);
    try testing.expect(std.mem.find(u8, add.text(), "unknown flag") == null);

    // And an ordinary title is unaffected by the scan.
    var ok = try r.call("add",
        \\"tree":"main","title":"an ordinary title","arc":true
    );
    defer ok.deinit();
    try testing.expect(!ok.isError());
}

// The decisions mechanism over MCP (01M2VFX27). `decision` is exposed;
// `migrate-decisions` deliberately is NOT — it is a one-shot migration an
// orchestrator runs once from the CLI, and its whole second pass is a report a
// human reads.
test "tools/call: decision raises a node, next withholds the work it blocks, list --decision finds it" {
    var r = try Repo.init(.{});
    defer r.deinit();

    var work = try r.call("add",
        \\"tree":"main","title":"the display fix","arc":true
    );
    defer work.deinit();
    const wid = std.mem.trimEnd(u8, work.text(), "\n");

    const args = try gpa.print(
        \\"tree":"main","question":"does TODO.md want the annotation?","from":"{s}","blocks":["{s}"]
    , .{ wid, wid });
    defer gpa.free(args);
    var d = try r.call("decision", args);
    defer d.deinit();
    try testing.expect(!d.isError());
    const did = std.mem.trimEnd(u8, d.text(), "\n");
    try testing.expectEqual(@as(usize, 26), did.len);

    // The frontier is empty: the question is not work, and the work waits on it.
    var nx = try r.call("next", "\"tree\":\"main\"");
    defer nx.deinit();
    try testing.expect(!nx.isError());
    try testing.expectEqualStrings("[]", std.mem.trim(u8, nx.text(), " \n"));

    // ...and the machine-readable way to find out why, which `next --json`
    // deliberately does not carry (an array has nowhere to put a tail).
    var ls = try r.call("list", "\"tree\":\"main\",\"decision\":true,\"state\":\"open\"");
    defer ls.deinit();
    try testing.expect(!ls.isError());
    try testing.expect(std.mem.find(u8, ls.text(), "does TODO.md want the annotation?") != null);

    // Ruling it releases the work, in one call.
    const rule_args = try gpa.print(
        \\"tree":"main","id":"{s}","text":"RULED: list --arc only"
    , .{did});
    defer gpa.free(rule_args);
    var ruled = try r.call("rule", rule_args);
    defer ruled.deinit();
    try testing.expect(!ruled.isError());

    var nx2 = try r.call("next", "\"tree\":\"main\"");
    defer nx2.deinit();
    try testing.expect(std.mem.find(u8, nx2.text(), "the display fix") != null);
    // Not as a ROW: the released task's own edges (`prereqs`, `raises`) do
    // name the decision now, which is the point of carrying them (01M32AJ90).
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, nx2.text(), .{});
    defer parsed.deinit();
    for (parsed.value.array.items) |row| {
        try testing.expect(std.mem.find(u8, row.object.get("title").?.string, "does TODO.md want") == null);
    }
}

test "tools/call: rule takes by/cites, show exposes them, provenance reports; a malformed combination is an error result" {
    var r = try Repo.init(.{});
    defer r.deinit();

    var q1 = try r.call("decision",
        \\"tree":"main","question":"base fork"
    );
    defer q1.deinit();
    const base = std.mem.trimEnd(u8, q1.text(), "\n");
    var q2 = try r.call("decision",
        \\"tree":"main","question":"citing fork"
    );
    defer q2.deinit();
    const cited = std.mem.trimEnd(u8, q2.text(), "\n");

    // NEGATIVE: rec-bot with no cites is refused and the fork stays open.
    const bad_args = try gpa.print(
        \\"tree":"main","id":"{s}","text":"R","by":"rec-bot"
    , .{cited});
    defer gpa.free(bad_args);
    var bad = try r.call("rule", bad_args);
    defer bad.deinit();
    try testing.expect(bad.isError());
    // NEGATIVE: an author outside the enum is refused.
    const bad2_args = try gpa.print(
        \\"tree":"main","id":"{s}","text":"R","by":"bob"
    , .{cited});
    defer gpa.free(bad2_args);
    var bad2 = try r.call("rule", bad2_args);
    defer bad2.deinit();
    try testing.expect(bad2.isError());

    // POSITIVE: scott, then a rec-bot closure citing it plus a doc.
    const ok1_args = try gpa.print(
        \\"tree":"main","id":"{s}","text":"R","by":"scott"
    , .{base});
    defer gpa.free(ok1_args);
    var ok1 = try r.call("rule", ok1_args);
    defer ok1.deinit();
    try testing.expect(!ok1.isError());
    const ok2_args = try gpa.print(
        \\"tree":"main","id":"{s}","text":"R","by":"rec-bot","cites":["{s}","design.md#x"]
    , .{ cited, base });
    defer gpa.free(ok2_args);
    var ok2 = try r.call("rule", ok2_args);
    defer ok2.deinit();
    try testing.expect(!ok2.isError());

    const show_args = try gpa.print(
        \\"tree":"main","id":"{s}"
    , .{cited});
    defer gpa.free(show_args);
    var sh = try r.call("show", show_args);
    defer sh.deinit();
    try testing.expect(std.mem.find(u8, sh.text(), "\"ruled_by\":\"rec-bot\"") != null);
    try testing.expect(std.mem.find(u8, sh.text(), "design.md#x") != null);

    // Everything traces: provenance is clean over MCP.
    var pv = try r.call("provenance",
        \\"tree":"main"
    );
    defer pv.deinit();
    try testing.expect(!pv.isError());
    try testing.expectEqualStrings("[]", std.mem.trim(u8, pv.text(), " \n"));
}

test "list/next: count and kind params (01M8NS98R)" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var a = try r.call("add", "\"tree\":\"main\",\"title\":\"one\"");
    a.deinit();
    var b = try r.call("add", "\"tree\":\"main\",\"title\":\"two\"");
    b.deinit();
    var c = try r.call("list", "\"tree\":\"main\",\"count\":true,\"limit\":1");
    defer c.deinit();
    try testing.expect(!c.isError());
    try testing.expectEqualStrings("2", std.mem.trim(u8, c.text(), " \n"));
    var k = try r.call("list", "\"tree\":\"main\",\"kind\":[\"decision\"],\"count\":true");
    defer k.deinit();
    try testing.expectEqualStrings("0", std.mem.trim(u8, k.text(), " \n"));
    var n = try r.call("next", "\"tree\":\"main\",\"kind\":[\"task\"],\"count\":true");
    defer n.deinit();
    try testing.expectEqualStrings("2", std.mem.trim(u8, n.text(), " \n"));
    var bad = try r.call("next", "\"tree\":\"main\",\"kind\":[\"task\",\"decision\"],\"count\":true");
    defer bad.deinit();
    try testing.expect(bad.isError());
    try testing.expect(std.mem.find(u8, bad.text(), "trk list --decision --state open") != null);
}

test "list/next: holder, priority and count_by params (01M6RFY2C)" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var a = try r.call("add", "\"tree\":\"main\",\"title\":\"one\",\"priority\":5");
    a.deinit();
    var b = try r.call("add", "\"tree\":\"main\",\"title\":\"two\"");
    b.deinit();
    var u = try r.call("list", "\"tree\":\"main\",\"priority\":\"unset\",\"count\":true");
    defer u.deinit();
    try testing.expectEqualStrings("1", std.mem.trim(u8, u.text(), " \n"));
    var rg = try r.call("list", "\"tree\":\"main\",\"priority\":\"..10\",\"count\":true");
    defer rg.deinit();
    try testing.expectEqualStrings("1", std.mem.trim(u8, rg.text(), " \n"));
    var h = try r.call("list", "\"tree\":\"main\",\"holder\":\"nobody\",\"count\":true");
    defer h.deinit();
    try testing.expectEqualStrings("0", std.mem.trim(u8, h.text(), " \n"));
    var c3 = try r.call("add", "\"tree\":\"main\",\"title\":\"three\"");
    defer c3.deinit();
    const id3 = std.mem.trimEnd(u8, c3.text(), "\n");
    const lease_args = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"state\":\"claimed\",\"holder\":\"lane-1\"", .{id3});
    defer gpa.free(lease_args);
    var lease = try r.call("state", lease_args);
    lease.deinit();
    var hi = try r.call("list", "\"tree\":\"main\",\"holder\":\"lane-1\",\"count\":true");
    defer hi.deinit();
    try testing.expectEqualStrings("1", std.mem.trim(u8, hi.text(), " \n"));
    var nh = try r.call("next", "\"tree\":\"main\",\"count\":true");
    defer nh.deinit();
    try testing.expectEqualStrings("2", std.mem.trim(u8, nh.text(), " \n"));
    var cb = try r.call("next", "\"tree\":\"main\",\"count_by\":\"rank\"");
    defer cb.deinit();
    try testing.expect(!cb.isError());
    try testing.expectEqualStrings("[{\"key\":\"5\",\"n\":1},{\"key\":\"unset\",\"n\":1}]", std.mem.trim(u8, cb.text(), " \n"));
    var bad = try r.call("list", "\"tree\":\"main\",\"count_by\":\"owner\"");
    defer bad.deinit();
    try testing.expect(bad.isError());
    var badp = try r.call("list", "\"tree\":\"main\",\"priority\":\"9..1\"");
    defer badp.deinit();
    try testing.expect(badp.isError());
}

// ------------------------------------------------------- CLI `--tree` (shared resolver)

/// One `trk` invocation as main.zig runs it: `select.select` (the same function
/// main calls) picks the root, then the store loads, the verb runs, and the
/// outcome maps to an exit code. Free `out` and `err`.
const Ran = struct {
    code: cli.ExitCode,
    out: []u8,
    err: []u8,

    fn deinit(self: Ran) void {
        gpa.free(self.out);
        gpa.free(self.err);
    }
    fn says(self: Ran, needle: []const u8) bool {
        return std.mem.find(u8, self.out, needle) != null or std.mem.find(u8, self.err, needle) != null;
    }
};

fn trk(start: []const u8, argv: []const []const u8, read_only: bool) !Ran {
    var start_dir = try std.Io.Dir.cwd().openDir(io, start, .{});
    defer start_dir.close(io);
    const res = try select.invoke(gpa, io, start_dir, start, argv, read_only, std.Io.File.stdin());
    defer gpa.free(res.warn);
    const err = try std.mem.concat(gpa, u8, &.{ res.warn, res.err });
    gpa.free(res.err);
    return .{ .code = res.code, .out = res.out, .err = err };
}

/// A real repo with one commit and a linked worktree `wt/lane-1` (which, the
/// store being uncommitted, has no `.tracker/` of its own).
fn repoWithWorktree() !Repo {
    var r = try Repo.init(.{ .real_git = true });
    errdefer r.deinit();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "x" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "add", "README" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "commit", "-q", "-m", "base" });
    try support.runGit(gpa, r.tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/lane-1" });
    return r;
}

fn wtPath(r: *const Repo) ![]u8 {
    return std.Io.Dir.path.join(gpa, &.{ r.root, "wt", "lane-1" });
}

test "splitTreeFlag: leading only, both spellings, bad values" {
    const a = try select.splitTreeFlag(&.{ "--tree", "main", "next" });
    try testing.expectEqualStrings("main", a.tree.?);
    try testing.expectEqual(@as(usize, 1), a.rest.len);
    const b = try select.splitTreeFlag(&.{ "--tree=wt/x", "list", "--json" });
    try testing.expectEqualStrings("wt/x", b.tree.?);
    try testing.expectEqual(@as(usize, 2), b.rest.len);
    const c = try select.splitTreeFlag(&.{ "next", "--tree", "main" }); // not leading: the verb's problem
    try testing.expect(c.tree == null);
    try testing.expectEqual(@as(usize, 3), c.rest.len);
    try testing.expectError(error.MissingValue, select.splitTreeFlag(&.{"--tree"}));
    try testing.expectError(error.MissingValue, select.splitTreeFlag(&.{ "--tree", "" }));
    try testing.expectError(error.MissingValue, select.splitTreeFlag(&.{"--tree="}));
    // A `-`-leading value is a flag, never a tree.
    try testing.expectError(error.MissingValue, select.splitTreeFlag(&.{ "--tree", "--help", "list" }));
    try testing.expectError(error.Twice, select.splitTreeFlag(&.{ "--tree", "a", "--tree", "b", "list" }));
    try testing.expectError(error.Twice, select.splitTreeFlag(&.{ "--tree", "a", "--tree=b", "list" }));
}

test "cli --tree: from a linked worktree, main reads main's uncommitted add and the bare form does not" {
    var r = try repoWithWorktree();
    defer r.deinit();
    var add = try r.call("add",
        \\"tree":"main","title":"only in main","arc":true
    );
    defer add.deinit();
    try testing.expect(!add.isError());
    const wt = try wtPath(&r);
    defer gpa.free(wt);

    const via_main = try trk(wt, &.{ "--tree", "main", "list" }, false);
    defer via_main.deinit();
    try testing.expectEqual(cli.ExitCode.ok, via_main.code);
    try testing.expect(std.mem.find(u8, via_main.out, "only in main") != null);

    const bare = try trk(wt, &.{"list"}, false);
    defer bare.deinit();
    try testing.expect(std.mem.find(u8, bare.out, "only in main") == null);

    const eq_form = try trk(r.root, &.{ "--tree=main", "list" }, false);
    defer eq_form.deinit();
    try testing.expect(std.mem.find(u8, eq_form.out, "only in main") != null);
}

test "cli --tree: a relative path is relative to the cwd, so `--tree .` inside a worktree selects that worktree" {
    var r = try repoWithWorktree();
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "wt/lane-1/.tracker");
    const wt = try wtPath(&r);
    defer gpa.free(wt);

    const add = try trk(wt, &.{ "--tree", ".", "add", "lane work", "--arc" }, false);
    defer add.deinit();
    try testing.expectEqual(cli.ExitCode.ok, add.code);
    var wt_dir = try r.tmp.dir.openDir(io, "wt/lane-1", .{});
    defer wt_dir.close(io);
    try testing.expectEqual(@as(usize, 1), try taskCount(wt_dir));
    try testing.expectEqual(@as(usize, 0), try taskCount(r.tmp.dir)); // main untouched

    // From the main checkout the same relative spelling names the worktree by
    // its path from THERE, and `.` means main.
    const rel = try trk(r.root, &.{ "--tree", "wt/lane-1", "list" }, false);
    defer rel.deinit();
    try testing.expect(std.mem.find(u8, rel.out, "lane work") != null);
    const dot = try trk(r.root, &.{ "--tree", ".", "list" }, false);
    defer dot.deinit();
    try testing.expect(std.mem.find(u8, dot.out, "lane work") == null);
}

test "cli --tree: a path that is not one of the repository's worktrees is a request error (exit 1)" {
    var r = try repoWithWorktree();
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "plain");
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try support.runGit(gpa, other.dir, &.{ "git", "init", "-q" });
    const other_abs = try other.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(other_abs);

    const cases = [_]struct { tree: []const u8, says: []const u8 }{
        .{ .tree = "plain", .says = "it has no .git" },
        .{ .tree = other_abs, .says = "separate repository" },
        .{ .tree = "nope", .says = "no such directory" },
    };
    for (cases) |cs| {
        const res = try trk(r.root, &.{ "--tree", cs.tree, "list" }, false);
        defer res.deinit();
        try testing.expectEqual(cli.ExitCode.request, res.code);
        try testing.expect(std.mem.find(u8, res.err, "refused") != null);
        try testing.expect(std.mem.find(u8, res.err, cs.says) != null);
        try testing.expect(std.mem.find(u8, res.err, "server") == null);
    }

    // A registered worktree with no `.tracker/` resolves but has no store: exit 3,
    // and `init` is the one verb allowed to create it there.
    const nostore = try trk(r.root, &.{ "--tree", "wt/lane-1", "list" }, false);
    defer nostore.deinit();
    try testing.expectEqual(cli.ExitCode.unavailable, nostore.code);
    try testing.expect(std.mem.find(u8, nostore.err, "no .tracker/") != null);
    const init = try trk(r.root, &.{ "--tree", "wt/lane-1", "init" }, false);
    defer init.deinit();
    try testing.expectEqual(cli.ExitCode.ok, init.code);
    try r.tmp.dir.access(io, "wt/lane-1/.tracker", .{});
    const after = try trk(r.root, &.{ "--tree", "wt/lane-1", "list" }, false);
    defer after.deinit();
    try testing.expectEqual(cli.ExitCode.ok, after.code);
}

test "cli --tree: TRK_READONLY still refuses a mutating verb under any tree, and allows a read" {
    var r = try repoWithWorktree();
    defer r.deinit();
    const wt = try wtPath(&r);
    defer gpa.free(wt);

    const bad = try trk(wt, &.{ "--tree", "main", "add", "x", "--arc" }, true);
    defer bad.deinit();
    try testing.expectEqual(cli.ExitCode.request, bad.code);
    try testing.expect(std.mem.find(u8, bad.out, "TRK_READONLY") != null);
    try testing.expectEqual(@as(usize, 0), try taskCount(r.tmp.dir));

    const ok = try trk(wt, &.{ "--tree", "main", "list" }, true);
    defer ok.deinit();
    try testing.expectEqual(cli.ExitCode.ok, ok.code);
}

test "cli --tree: help requests ignore the tree, a real verb does not" {
    var r = try repoWithWorktree();
    defer r.deinit();
    const helps = [_][]const []const u8{
        &.{ "--tree", "bogus", "help" },
        &.{ "--tree", "bogus", "help", "next" },
        &.{ "--tree", "bogus", "--help" },
        &.{ "--tree", "bogus", "next", "--help" },
        &.{ "--tree", "bogus", "next", "-h" },
        &.{ "--tree", "bogus" },
    };
    for (helps) |argv| {
        const res = try trk(r.root, argv, false);
        defer res.deinit();
        try testing.expectEqual(cli.ExitCode.ok, res.code);
        try testing.expect(std.mem.find(u8, res.out, "trk") != null);
    }
    const real = try trk(r.root, &.{ "--tree", "bogus", "list" }, false);
    defer real.deinit();
    try testing.expectEqual(cli.ExitCode.request, real.code);
}

test "cli --tree: misuse gets a pointed message (exit 1)" {
    var r = try repoWithWorktree();
    defer r.deinit();
    const cases = [_]struct { argv: []const []const u8, says: []const u8 }{
        .{ .argv = &.{ "--tree", "--help", "list" }, .says = "needs a value" },
        .{ .argv = &.{"--tree"}, .says = "needs a value" },
        .{ .argv = &.{ "--tree", "main", "--tree", "main", "list" }, .says = "given twice" },
        .{ .argv = &.{ "--tree", "main", "mcp-serve" }, .says = "MCP takes" },
        .{ .argv = &.{ "list", "--tree", "main" }, .says = "must come BEFORE the verb" },
    };
    for (cases) |cs| {
        const res = try trk(r.root, cs.argv, false);
        defer res.deinit();
        try testing.expectEqual(cli.ExitCode.request, res.code);
        try testing.expect(res.says(cs.says));
    }
}

test "cli --tree: store-free verbs ignore --tree and need no store" {
    var r = try Repo.init(.{});
    defer r.deinit();
    try r.tmp.dir.deleteTree(io, ".tracker");
    const res = try trk(r.root, &.{ "--tree", "main", "version" }, false);
    defer res.deinit();
    try testing.expectEqual(cli.ExitCode.ok, res.code);
    try testing.expect(std.mem.find(u8, res.out, "trk") != null);
}

test "cli mcp-serve: extra arguments are refused through the unknown-flag path; --tree does not apply" {
    var r = try Repo.init(.{});
    defer r.deinit();
    const bad = try trk(r.root, &.{ "mcp-serve", "--bogus" }, false);
    defer bad.deinit();
    try testing.expectEqual(cli.ExitCode.request, bad.code);
    try testing.expect(bad.says("--bogus"));
    const help = try trk(r.root, &.{ "mcp-serve", "--help" }, false);
    defer help.deinit();
    try testing.expectEqual(cli.ExitCode.ok, help.code);
    const tree = try trk(r.root, &.{ "--tree", "main", "mcp-serve" }, false);
    defer tree.deinit();
    try testing.expectEqual(cli.ExitCode.request, tree.code);
    try testing.expect(tree.says("does not apply to mcp-serve"));
}

test "TRK_READONLY lookup fails closed: only a missing or empty variable is writable" {
    try testing.expect(!select.readOnlyFrom(gpa, error.EnvironmentVariableMissing));
    try testing.expect(select.readOnlyFrom(gpa, error.OutOfMemory));
    try testing.expect(select.readOnlyFrom(gpa, error.InvalidWtf8));
    try testing.expect(!select.readOnlyFrom(gpa, try gpa.dupe(u8, "")));
    try testing.expect(select.readOnlyFrom(gpa, try gpa.dupe(u8, "1")));
}

test "Trees.init: a stale .git file is refused up front, so --tree and MCP never write the worktree's own store" {
    var r = try Repo.init(.{});
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "stale");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "stale/.git", .data = "gitdir: ../gone/.git/worktrees/stale\n" });
    const start = try std.Io.Dir.path.join(gpa, &.{ r.root, "stale" });
    defer gpa.free(start);
    const res = try trk(start, &.{ "--tree", "main", "list" }, false);
    defer res.deinit();
    try testing.expectEqual(cli.ExitCode.request, res.code);
    try testing.expect(res.says("stale .git file"));
}

test "cli --tree: outside a git repository \"main\" is the start dir; any other tree is refused precisely, never suggesting init" {
    // A tmpDir is inside this checkout, so a real "outside git" is unavailable:
    // hand `Trees.open` the Trees `Trees.init` yields there (no common dir).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");
    const abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(abs);
    const trees: discover.Trees = .{ .gpa = gpa, .io = io, .main_root = abs, .common_dir = null };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var msg: std.ArrayList(u8) = .empty;
    var d = try trees.open(arena_state.allocator(), "main", abs, &msg, false);
    d.close(io);
    try testing.expectEqual(@as(usize, 0), msg.items.len);

    try testing.expectError(error.Refused, trees.open(arena_state.allocator(), abs, abs, &msg, false));
    try testing.expect(std.mem.find(u8, msg.items, "not inside a git repository") != null);
    try testing.expect(std.mem.find(u8, msg.items, "init") == null);
}

test "mcp tree: outside a git repository \"main\" works and a path tree is refused precisely" {
    var r = try Repo.init(.{});
    defer r.deinit();
    // Swap in the Trees `Trees.init` yields outside git (no common dir); the
    // fixture's tmpDir is inside this checkout, so a real one is unavailable.
    r.server.trees.deinit();
    r.server.trees = .{ .gpa = gpa, .io = io, .main_root = try gpa.dupe(u8, r.root), .common_dir = null };

    var ok = try r.call("list", "\"tree\":\"main\"");
    defer ok.deinit();
    try testing.expect(!ok.isError());

    const path_args = try gpa.print("\"tree\":{f}", .{std.json.fmt(r.root, .{})});
    defer gpa.free(path_args);
    var bad = try r.call("list", path_args);
    defer bad.deinit();
    try testing.expect(bad.isError());
    try testing.expect(std.mem.find(u8, bad.text(), "not inside a git repository") != null);
}

test "cli --tree: a separate-git-dir main checkout is refused with an accurate reason" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "m");
    try support.runGit(gpa, tmp.dir, &.{ "git", "-C", "m", "init", "-q", "--separate-git-dir", "../gd" });
    try support.runGit(gpa, tmp.dir, &.{ "git", "-C", "m", "config", "user.email", "t@example.com" });
    try support.runGit(gpa, tmp.dir, &.{ "git", "-C", "m", "config", "user.name", "t" });
    try support.runGit(gpa, tmp.dir, &.{ "git", "-C", "m", "commit", "-q", "--allow-empty", "-m", "base" });
    try support.runGit(gpa, tmp.dir, &.{ "git", "-C", "m", "worktree", "add", "-q", "../wt" });
    const wt = try tmp.dir.realPathFileAlloc(io, "wt", gpa);
    defer gpa.free(wt);
    const res = try trk(wt, &.{ "--tree", "main", "list" }, false);
    defer res.deinit();
    try testing.expectEqual(cli.ExitCode.request, res.code);
    try testing.expect(std.mem.find(u8, res.err, "can't be located without git") != null);
    try testing.expect(std.mem.find(u8, res.err, "is bare") == null);
}

test "tools/call: show takes an ids array beside id; list/next take opt-in fields, default stays the full row" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var got: [2][]u8 = undefined;
    for (&got, 0..) |*slot, n| {
        const a = try gpa.print("\"tree\":\"main\",\"title\":\"t{d}\",\"body\":\"l1\\nl2\\nl3\"", .{n});
        defer gpa.free(a);
        var add = try r.call("add", a);
        defer add.deinit();
        slot.* = try gpa.dupe(u8, std.mem.trimEnd(u8, add.text(), "\n"));
    }
    defer for (got) |g| gpa.free(g);

    {
        const a = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\",\"{s}\"],\"tail\":1", .{ got[0], got[1] });
        defer gpa.free(a);
        var c = try r.call("show", a);
        defer c.deinit();
        try testing.expect(!c.isError());
        const v = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer v.deinit();
        try testing.expectEqual(@as(usize, 2), v.value.array.items.len);
        try testing.expectEqualStrings("l3", v.value.array.items[0].object.get("body").?.string);
    }
    {
        // Single `id` alone: still one object.
        const a = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\"", .{got[0]});
        defer gpa.free(a);
        var c = try r.call("show", a);
        defer c.deinit();
        const v = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer v.deinit();
        try testing.expect(v.value == .object);
    }
    {
        // One unknown id among live ones: the call is an error result, but every
        // row is still returned (the live one resolved, the other is absent).
        const a = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\",\"01ZZZZZZZZ\"]", .{got[0]});
        defer gpa.free(a);
        var c = try r.call("show", a);
        defer c.deinit();
        try testing.expect(c.isError());
        try testing.expect(std.mem.find(u8, c.text(), "\"resolution\":\"absent\"") != null);
        try testing.expect(std.mem.find(u8, c.text(), "\"resolution\":\"live\"") != null);
    }
    {
        // ONE element in `ids` still means the resolution array, not a bare object.
        const a = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\"]", .{got[0]});
        defer gpa.free(a);
        var c = try r.call("show", a);
        defer c.deinit();
        try testing.expect(!c.isError());
        const v = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer v.deinit();
        try testing.expectEqual(@as(usize, 1), v.value.array.items.len);
        try testing.expectEqualStrings("live", v.value.array.items[0].object.get("resolution").?.string);
    }
    {
        // A show-only key is not a valid `fields` entry on list.
        var c = try r.call("list", "\"tree\":\"main\",\"fields\":[\"resolution\"]");
        defer c.deinit();
        try testing.expect(c.isError());
    }
    {
        var c = try r.call("list", "\"tree\":\"main\",\"fields\":[\"id\",\"title\"]");
        defer c.deinit();
        try testing.expect(!c.isError());
        const v = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer v.deinit();
        try testing.expectEqual(@as(usize, 2), v.value.array.items[0].object.count());
    }
    {
        // Default: the full row, no `fields` needed.
        var c = try r.call("next", "\"tree\":\"main\"");
        defer c.deinit();
        const v = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer v.deinit();
        try testing.expect(v.value.array.items[0].object.count() > 10);
    }
    {
        var c = try r.call("next", "\"tree\":\"main\",\"fields\":[\"nope\"]");
        defer c.deinit();
        try testing.expect(c.isError());
        try testing.expect(std.mem.find(u8, c.text(), "not a row key") != null);
    }
}

test "tools/call: TRK_READONLY refuses archive whose --out VALUE is the text --dry-run, and writes no file" {
    var r = try Repo.init(.{ .read_only = true });
    defer r.deinit();
    var out = try r.call("archive",
        \\"tree":"main","out":"--dry-run"
    );
    defer out.deinit();
    try testing.expect(out.isError());
    try testing.expect(std.mem.find(u8, out.text(), "TRK_READONLY") != null);
    try testing.expectError(error.FileNotFound, r.tmp.dir.access(io, "--dry-run", .{}));
    // The real preview is still a read.
    var dry = try r.call("archive",
        \\"tree":"main","dry_run":true
    );
    defer dry.deinit();
    try testing.expect(!dry.isError());
}

// ---- replaced-binary note (01M8PVN9A). The identity is injected: a tmpDir file stands in for the executable.

const replaced_marker = "has since been replaced on disk";

fn exeNoteTest(setup: enum { unchanged, rewritten, renamed_same_size, deleted, unwatched, stale_baseline }) !void {
    var r = try Repo.init(.{});
    defer r.deinit();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "fake-trk", .data = "build one" });
    const exe_path = try gpa.print("{s}/fake-trk", .{r.root});
    defer gpa.free(exe_path);
    if (setup == .stale_baseline) {
        // The running image was a different file than the one the path names now.
        try r.tmp.dir.writeFile(io, .{ .sub_path = "image", .data = "build one" });
        const img = try r.tmp.dir.statFile(io, "image", .{});
        try r.tmp.dir.writeFile(io, .{ .sub_path = "fake-trk", .data = "build two" });
        try r.server.watchExecutable(exe_path, img);
    } else if (setup != .unwatched) try r.server.watchExecutable(exe_path, null);
    switch (setup) {
        .rewritten => try r.tmp.dir.writeFile(io, .{ .sub_path = "fake-trk", .data = "build two, longer" }),
        .renamed_same_size => {
            try r.tmp.dir.writeFile(io, .{ .sub_path = "fake-trk.new", .data = "build 222" });
            try r.tmp.dir.rename("fake-trk.new", r.tmp.dir, "fake-trk", io);
        },
        .deleted => try r.tmp.dir.deleteFile(io, "fake-trk"),
        else => {},
    }
    var c = try r.call("version", "\"tree\":\"main\"");
    defer c.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const all = try c.allText(&buf);
    try testing.expect(!c.isError());
    try testing.expect(c.text().len != 0);
    try testing.expect(std.mem.find(u8, c.text(), replaced_marker) == null);
    const want = switch (setup) {
        .unchanged, .unwatched => false,
        else => true,
    };
    try testing.expectEqual(want, std.mem.find(u8, all, replaced_marker) != null);
}

test "replaced binary: unchanged file gets no note" {
    try exeNoteTest(.unchanged);
}

test "replaced binary: rewritten file adds a note and the call still succeeds" {
    try exeNoteTest(.rewritten);
}

test "replaced binary: deleted file adds a note" {
    try exeNoteTest(.deleted);
}

test "replaced binary: no recorded path means no note" {
    try exeNoteTest(.unwatched);
}

test "replaced binary: same-size replace by rename is caught by identity" {
    try exeNoteTest(.renamed_same_size);
}

test "replaced binary: baseline from the running image differing from the path notes on the first call" {
    try exeNoteTest(.stale_baseline);
}

test "tools/call: tree takes an optional id — the whole arc forest without it, one arc's tree with it" {
    var r = try Repo.init(.{});
    defer r.deinit();

    var add = try r.call("add",
        \\"tree":"main","title":"Forest arc","arc":true
    );
    defer add.deinit();
    try testing.expect(!add.isError());
    const arc_id = std.mem.trimEnd(u8, add.text(), "\n");
    const mem_args = try gpa.print("\"tree\":\"main\",\"title\":\"member\",\"in\":\"{s}\"", .{arc_id});
    defer gpa.free(mem_args);
    var mem = try r.call("add", mem_args);
    defer mem.deinit();
    try testing.expect(!mem.isError());

    {
        var c = try r.call("tree",
            \\"tree":"main"
        );
        defer c.deinit();
        try testing.expect(!c.isError());
        const p = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer p.deinit();
        const roots = p.value.object.get("roots").?.array.items;
        try testing.expectEqual(@as(usize, 1), roots.len);
        try testing.expectEqualStrings(arc_id, roots[0].object.get("id").?.string);
        try testing.expect(roots[0].object.get("arc").?.bool);
        const kid = roots[0].object.get("children").?.array.items[0];
        try testing.expectEqualStrings("in", kid.object.get("via").?.string);
    }
    {
        const a = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\"", .{arc_id});
        defer gpa.free(a);
        var c = try r.call("tree", a);
        defer c.deinit();
        try testing.expect(!c.isError());
        const p = try std.json.parseFromSlice(Value, gpa, c.text(), .{});
        defer p.deinit();
        try testing.expectEqualStrings(arc_id, p.value.object.get("id").?.string);
        try testing.expect(p.value.object.get("roots") == null);
        try testing.expect(p.value.object.get("progress") != null);
    }
}

// ------------------------------------------------- lock resources exhausted

// Windows' INSUFFICIENT_RESOURCES (`windowsLock`) is the only natural source of
// `LockResourcesExhausted`; `Store.test_lock_exhausted` raises it here so every
// surface downstream of the mapping is pinned on any host (01M9TXYNB).

test "lock resources exhausted on write: the CLI and an MCP call say so once, exit 3, write nothing" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var seed = try r.call("add", "\"tree\":\"main\",\"title\":\"kept\"");
    seed.deinit();

    tracker.Store.test_lock_exhausted = .exclusive;
    defer tracker.Store.test_lock_exhausted = null;

    // Reads take only a shared lock: unaffected.
    const ls = try trk(r.root, &.{"list"}, false);
    defer ls.deinit();
    try testing.expectEqual(cli.ExitCode.ok, ls.code);
    try testing.expect(ls.says("kept"));

    const add = try trk(r.root, &.{ "add", "refused task" }, false);
    defer add.deinit();
    try testing.expectEqual(cli.ExitCode.unavailable, add.code);
    try testing.expectEqualStrings(cli.lock_resources_message, add.out);
    try testing.expect(std.mem.find(u8, add.err, "trk: error:") == null);

    var call = try r.call("add", "\"tree\":\"main\",\"title\":\"refused tool task\"");
    defer call.deinit();
    try testing.expect(call.isError());
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const said = try call.allText(&buf);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, cli.lock_resources_message));

    tracker.Store.test_lock_exhausted = null;
    try testing.expectEqual(@as(usize, 1), try taskCount(r.tmp.dir));
}

test "lock resources exhausted on load: the CLI and an MCP call say so, exit 3, no generic load failure" {
    var r = try Repo.init(.{});
    defer r.deinit();
    // A log to lock: an empty store's load takes no lock at all.
    var seed = try r.call("add", "\"tree\":\"main\",\"title\":\"kept\"");
    seed.deinit();

    tracker.Store.test_lock_exhausted = .shared;
    defer tracker.Store.test_lock_exhausted = null;

    const ls = try trk(r.root, &.{"list"}, false);
    defer ls.deinit();
    try testing.expectEqual(cli.ExitCode.unavailable, ls.code);
    try testing.expectEqualStrings(cli.lock_resources_message, ls.err);
    try testing.expectEqualStrings("", ls.out);

    var call = try r.call("list", "\"tree\":\"main\"");
    defer call.deinit();
    try testing.expect(call.isError());
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try testing.expectEqualStrings(cli.lock_resources_message, try call.allText(&buf));
}

// ---------------------------------------------------------------- reply bound

/// Four tasks whose bodies together pass `mcp.max_reply_bytes`, plus one small
/// task titled "needle".
fn seedPastReplyBound(r: *Repo) !void {
    const body = try gpa.alloc(u8, mcp.max_reply_bytes / 4 + 64 * 1024);
    defer gpa.free(body);
    @memset(body, 'x');
    for (0..4) |i| {
        const args = try gpa.print("\"tree\":\"main\",\"title\":\"big {d}\",\"body\":\"{s}\"", .{ i, body });
        defer gpa.free(args);
        var a = try r.call("add", args);
        defer a.deinit();
        try testing.expect(!a.isError());
    }
    var n = try r.call("add", "\"tree\":\"main\",\"title\":\"needle\"");
    defer n.deinit();
    try testing.expect(!n.isError());
}

test "reply bound: a list past the bound is refused with count, size and how to narrow; the server answers the next call (01MAP81G1)" {
    var r = try Repo.init(.{});
    defer r.deinit();
    try seedPastReplyBound(&r);

    const input =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list","arguments":{"tree":"main"}}}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list","arguments":{"tree":"main","limit":1}}}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list","arguments":{"tree":"main","term":["needle"]}}}
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list","arguments":{"tree":"main","no_body":true}}}
    ;
    var in = std.Io.Reader.fixed(input);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try r.server.serve(&in, &out.writer);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        // The property itself: no line, newline included, passes the bound.
        try testing.expect(line.len + 1 <= mcp.max_reply_bytes);
        const p = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer p.deinit();
        try testing.expectEqual(@as(i64, @intCast(n + 1)), p.value.object.get("id").?.integer);
        const res = p.value.object.get("result").?.object;
        const text = res.get("content").?.array.items[0].object.get("text").?.string;
        if (n == 0) {
            try testing.expect(res.get("isError").?.bool);
            try testing.expect(std.mem.find(u8, text, "reply refused: `list` answered 5 rows (") != null);
            const size = try gpa.print("{d} bytes per reply", .{mcp.max_reply_bytes});
            defer gpa.free(size);
            try testing.expect(std.mem.find(u8, text, size) != null);
            try testing.expect(std.mem.find(u8, text, "not an empty result") != null);
            for ([_][]const u8{ "`term`", "`tag`", "`state`", "`limit`", "`no_body`", "`count`" }) |hint|
                try testing.expect(std.mem.find(u8, text, hint) != null);
            try testing.expect(std.mem.find(u8, text, "COMPLETED") == null);
            continue;
        }
        try testing.expect(!res.get("isError").?.bool);
        const rows = try std.json.parseFromSlice(Value, gpa, text, .{});
        defer rows.deinit();
        try testing.expectEqual(@as(usize, if (n == 3) 5 else 1), rows.value.array.items.len);
        if (n == 2) try testing.expectEqualStrings("needle", rows.value.array.items[0].object.get("title").?.string);
    }
    try testing.expectEqual(@as(usize, 4), n);
}

test "reply bound: the refusal offers each tool only arguments it has, and says when a write already landed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Every suggested name is a real parameter of some tool.
    for (mcp.narrowing_params) |name| {
        var found = false;
        for (&cli.Cli.verbs) |*v| for (v.exposure.toolList()) |t| for (t.params) |p| {
            if (std.mem.eql(u8, p.name, name)) found = true;
        };
        try testing.expect(found);
    }

    const tree = mcp.findTool("tree").?.tool;
    const m_tree = try mcp.Server.oversizeMessage(arena, tree, "[{},{}]", 99, false);
    try testing.expect(std.mem.find(u8, m_tree, "answered 2 rows") != null);
    try testing.expect(std.mem.find(u8, m_tree, "Narrow the call with: `id`.") != null);
    try testing.expect(std.mem.find(u8, m_tree, "`limit`") == null);

    const show = mcp.findTool("show").?.tool;
    const m_show = try mcp.Server.oversizeMessage(arena, show, "[{}]", 99, false);
    try testing.expect(std.mem.find(u8, m_show, "`head`, `tail`, `match`, fewer `ids`.") != null);

    const compact = mcp.findTool("compact").?.tool;
    const m_ran = try mcp.Server.oversizeMessage(arena, compact, "a\nb\n", 99, true);
    try testing.expect(std.mem.find(u8, m_ran, "answered 2 lines") != null);
    try testing.expect(std.mem.find(u8, m_ran, "COMPLETED") != null);
}

test "countRows: top-level array elements, strings and nesting ignored; anything else is lines" {
    const cases = [_]struct { []const u8, usize, bool }{
        .{ "[]\n", 0, true },
        .{ "[ ]", 0, true },
        .{ "[{}]", 1, true },
        .{ "[1,2,3]\n", 3, true },
        .{ "[{\"a\":[1,2],\"b\":\"x,]\\\"[,\"},{\"c\":{\"d\":[3,4]}}]", 2, true },
        .{ "", 0, false },
        .{ "7\n", 1, false },
        .{ "a\nb", 2, false },
        .{ "{\"a\":[1,2]}\n", 1, false },
    };
    for (cases) |c| {
        const got = mcp.countRows(c[0]);
        try testing.expectEqual(c[1], got.n);
        try testing.expectEqual(c[2], got.unit == .rows);
    }
}

// ------------------------------------------- held arcs, release by list

test "cli_only_flags: each is the verb's own flag, says why, and is no tool parameter" {
    var n: usize = 0;
    for (cli.Cli.verbs) |v| for (v.cli_only_flags) |c| {
        n += 1;
        try testing.expect(c.why.len != 0);
        for (v.flags) |fl| {
            if (std.mem.eql(u8, fl, c.flag)) break;
        } else return error.NotAFlagOfTheVerb;
        for (v.exposure.toolList()) |t| for (t.params) |prm|
            if (prm.flag) |fl| try testing.expect(!std.mem.eql(u8, fl, c.flag));
    };
    try testing.expectEqual(@as(usize, 1), n);
}

test "tools/call: unheld on next and list, no despite_hold on state, release by ids" {
    var r = try Repo.init(.{});
    defer r.deinit();
    var ids: [3][]u8 = undefined; // arc root, its member, a free arc root
    for (&ids, [_][]const u8{ "\"title\":\"root\",\"arc\":true", "\"title\":\"member\"", "\"title\":\"free\",\"arc\":true" }, 0..) |*slot, extra, i| {
        const in = if (i == 1) try gpa.print(",\"in\":\"{s}\"", .{ids[0]}) else try gpa.dupe(u8, "");
        defer gpa.free(in);
        const a = try gpa.print("\"tree\":\"main\",{s}{s}", .{ extra, in });
        defer gpa.free(a);
        var c = try r.call("add", a);
        defer c.deinit();
        try testing.expect(!c.isError());
        slot.* = try gpa.dupe(u8, std.mem.trimEnd(u8, c.text(), "\n"));
    }
    defer for (ids) |i| gpa.free(i);
    const Step = struct { tool: []const u8, args: []const u8, err: bool = false, has: []const u8 = "", hasnt: []const u8 = "\x00" };
    const claim_root = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"state\":\"claimed\",\"holder\":\"h1\"", .{ids[0]});
    defer gpa.free(claim_root);
    const despite = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"state\":\"claimed\",\"holder\":\"x\",\"despite_hold\":true", .{ids[1]});
    defer gpa.free(despite);
    const other = try gpa.print("\"tree\":\"main\",\"id\":\"{s}\",\"state\":\"claimed\",\"holder\":\"x\"", .{ids[1]});
    defer gpa.free(other);
    const claim_free = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\"],\"state\":\"claimed\",\"holder\":\"x\"", .{ids[2]});
    defer gpa.free(claim_free);
    const rel = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\",\"{s}\",\"{s}\"],\"holder\":\"h1\"", .{ ids[0], ids[1], ids[2] });
    defer gpa.free(rel);
    const no_holder = try gpa.print("\"tree\":\"main\",\"ids\":[\"{s}\",\"{s}\"]", .{ ids[0], ids[1] });
    defer gpa.free(no_holder);
    for ([_]Step{
        .{ .tool = "state", .args = claim_root },
        .{ .tool = "next", .args = "\"tree\":\"main\"", .has = "\"title\":\"member\"" },
        .{ .tool = "next", .args = "\"tree\":\"main\",\"unheld\":true", .has = "\"title\":\"free\"", .hasnt = "\"title\":\"member\"" },
        .{ .tool = "list", .args = "\"tree\":\"main\",\"unheld\":true", .has = "\"title\":\"free\"", .hasnt = "\"title\":\"member\"" },
        .{ .tool = "state", .args = despite, .err = true, .has = "unknown argument 'despite_hold'" },
        .{ .tool = "state", .args = other, .err = true, .has = "arc_held" },
        .{ .tool = "state", .args = claim_free },
        .{ .tool = "release", .args = no_holder, .err = true, .has = "--holder" },
        .{ .tool = "release", .args = rel, .err = true, .has = "held_by_other: held by x" },
        .{ .tool = "list", .args = "\"tree\":\"main\",\"state\":\"claimed\"", .has = "\"title\":\"free\"", .hasnt = "\"title\":\"root\"" },
    }) |st| {
        var c = try r.call(st.tool, st.args);
        defer c.deinit();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        const text = try c.allText(&buf);
        errdefer std.debug.print("{s} {s}\n -> {s}\n", .{ st.tool, st.args, text });
        try testing.expectEqual(st.err, c.isError());
        try testing.expect(std.mem.find(u8, text, st.has) != null);
        try testing.expect(std.mem.find(u8, text, st.hasnt) == null);
    }
}
