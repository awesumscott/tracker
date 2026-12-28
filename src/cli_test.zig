// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! CLI + projection tests. Drive the `Cli` against a tmpDir-backed Store and
//! assert against the accumulated output buffer (no real stdout/TTY). Covers:
//! arg parsing (add with --in/--needs/--tag), prefix resolution (unique /
//! ambiguous / shortId), the `render` markdown projection (invariants +
//! determinism), and `tree` DAG cycle-safety (diamond prints D once + once as
//! seen, never loops).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const tracker = @import("tracker");
const cli = @import("cli.zig");
const support = @import("test_support");

const Store = tracker.Store;
const Ulid = tracker.Ulid;
const ulid = tracker.ulid;
const io = testing.io;

/// A distinct, time-ordered id per call. Only the timestamp half of an id is deterministic
/// (the random half comes from `io`), so never assert on id characters.
var mint_n: u48 = 0;
fn mintId() Ulid {
    mint_n += 1;
    return support.mintId(2_000_000, mint_n);
}

/// Advance the store's test clock by 10 ms (starting from the wall clock), so the next
/// write is stamped strictly after every earlier one without sleeping.
fn tick(f: *Fixture) void {
    const now = f.store.test_clock_ms orelse std.Io.Timestamp.now(io, .real).toMilliseconds();
    f.store.test_clock_ms = now + 10;
}

/// Build a Cli over a fresh tmpDir store. Caller deinits via `Fixture.deinit`.
const Fixture = struct {
    tmp: testing.TmpDir,
    store: *Store,
    out: *std.ArrayList(u8),
    /// The separate stderr-bound buffer (arc-less `add` warnings). Cleared by
    /// `run`/`runExpectErr` just like `out` so each test call starts fresh.
    warn: *std.ArrayList(u8),
    c: *cli.Cli,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const store = try alloc.create(Store);
        errdefer alloc.destroy(store);
        store.* = Store.open(alloc, io, tmp.dir);
        errdefer store.deinit();
        try store.load();
        const out = try alloc.create(std.ArrayList(u8));
        errdefer alloc.destroy(out);
        out.* = .empty;
        const warn = try alloc.create(std.ArrayList(u8));
        errdefer alloc.destroy(warn);
        warn.* = .empty;
        const c = try alloc.create(cli.Cli);
        errdefer alloc.destroy(c);
        c.* = .{ .gpa = alloc, .io = io, .store = store, .dir = tmp.dir, .out = out, .warn = warn };
        return .{ .tmp = tmp, .store = store, .out = out, .warn = warn, .c = c, .alloc = alloc };
    }

    fn run(self: *Fixture, args: []const []const u8) !void {
        self.out.clearRetainingCapacity();
        self.warn.clearRetainingCapacity();
        try self.c.run(args);
    }

    /// Run expecting a CliError; returns the error so the test can match it.
    fn runExpectErr(self: *Fixture, args: []const []const u8) anyerror {
        self.out.clearRetainingCapacity();
        self.warn.clearRetainingCapacity();
        if (self.c.run(args)) |_| return error.TestUnexpectedSuccess else |e| return e;
    }

    /// Drop the in-memory fold and re-read the store from disk — what the NEXT
    /// `trk` invocation sees. Needed after `compact`, whose GC is a property of
    /// the files it wrote and NOT of the process that wrote them: the compacting
    /// process still holds every task it just removed, so asserting against it
    /// would prove nothing about what a reader finds. `self.c.store` keeps
    /// pointing at the same heap slot, so the Cli follows.
    fn reopen(self: *Fixture) !void {
        self.store.deinit();
        self.store.* = Store.open(self.alloc, io, self.tmp.dir);
        try self.store.load();
    }

    fn deinit(self: *Fixture) void {
        self.c.deinit();
        self.alloc.destroy(self.c);
        self.out.deinit(self.alloc);
        self.alloc.destroy(self.out);
        self.warn.deinit(self.alloc);
        self.alloc.destroy(self.warn);
        self.store.deinit();
        self.alloc.destroy(self.store);
        self.tmp.cleanup();
    }
};

// ----------------------------------------------------------- arg parsing

test "add with --tag/--in/--needs produces the right event sequence" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Seed an arc and a prereq directly (full ids).
    const arc = mintId();
    const pre = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc root" } });
    try f.store.append(.{ .add = .{ .id = pre, .title = "Prereq" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });

    // `trk add "New task" --tag wm --tag metal --in <arc> --seq 3 --needs <pre> --priority -5`
    try f.run(&.{ "add", "New task", "--tag", "wm", "--tag", "metal", "--in", &arc.text, "--seq", "3", "--needs", &pre.text, "--priority", "-5" });

    // The store should now have 3 tasks; find the new one (not arc/pre).
    try testing.expectEqual(@as(usize, 3), f.store.count());
    const ids = try f.store.allIds(alloc);
    defer alloc.free(ids);
    var new_id: ?Ulid = null;
    for (ids) |id| {
        if (!id.eql(arc) and !id.eql(pre)) new_id = id;
    }
    const nid = new_id.?;
    const t = f.store.get(nid).?;
    try testing.expectEqualStrings("New task", t.title);
    try testing.expectEqual(@as(i32, -5), t.priority);
    try testing.expectEqual(@as(usize, 2), t.tags.items.len);
    try testing.expectEqualStrings("wm", t.tags.items[0]);
    try testing.expectEqualStrings("metal", t.tags.items[1]);

    // The `in` edge with seq 3 exists.
    var found_in = false;
    for (f.store.ins.items) |e| {
        if (e.task.eql(nid) and e.arc.eql(arc)) {
            try testing.expectEqual(@as(i32, 3), e.seq);
            found_in = true;
        }
    }
    try testing.expect(found_in);

    // The `needs` edge new->pre exists.
    var found_dep = false;
    for (f.store.needs.items) |e| {
        if (e.from.eql(nid) and e.to.eql(pre)) found_dep = true;
    }
    try testing.expect(found_dep);

    // Quiet by default: output is exactly the new task's full ULID (+ newline),
    // scriptable with no parsing.
    try testing.expect(std.mem.find(u8, f.out.items, &nid.text) != null);
    try testing.expect(std.mem.find(u8, f.out.items, "added ") == null);
}

test "add default prints ONLY the full ULID; -v prints the friendly form" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Default: bare 26-char ULID + newline, nothing else (ID=$(trk add ...)).
    try f.run(&.{ "add", "Quiet task" });
    try testing.expectEqual(@as(usize, ulid.len + 1), f.out.items.len);
    try testing.expectEqual(@as(u8, '\n'), f.out.items[ulid.len]);
    try testing.expect(std.mem.find(u8, f.out.items, "added ") == null);
    const nid = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]); // parses => a valid ULID
    try testing.expect(f.store.get(nid) != null);

    // -v: the human form.
    try f.run(&.{ "add", "Loud task", "-v" });
    try testing.expect(std.mem.find(u8, f.out.items, "added ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "  (") != null); // short (full)

    // The long spelling is the same switch.
    try f.run(&.{ "add", "Verbose task", "--verbose" });
    try testing.expect(std.mem.startsWith(u8, f.out.items, "added "));
    try testing.expect(std.mem.find(u8, f.out.items, "  (") != null);
}

test "add with a bad --needs id fails cleanly and adds nothing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const e = f.runExpectErr(&.{ "add", "T", "--needs", "ZZZZZZ" });
    try testing.expectEqual(cli.CliError.NoSuchId, e);
    try testing.expectEqual(@as(usize, 0), f.store.count()); // nothing minted
    try testing.expect(std.mem.find(u8, f.out.items, "no task matches prefix") != null);
}

test "unknown command and unknown flag error cleanly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try testing.expectEqual(cli.CliError.UnknownCommand, f.runExpectErr(&.{"frobnicate"}));
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "add", "T", "--nope" }));
}

test "state rejects a bad state name cleanly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    const e = f.runExpectErr(&.{ "state", &a.text, "frozen" });
    try testing.expectEqual(cli.CliError.BadState, e);
}

test "state submitted: settable, marked distinctly in list/render, absent from next" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "builder self-report" } });

    try f.run(&.{ "state", &a.text, "submitted" });
    try testing.expectEqual(tracker.State.submitted, f.store.get(a).?.state);

    // list: the marker distinguishes it from plain open, and it's the
    // default-visible bucket (no --state needed, unlike archived).
    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "[s] ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "builder self-report") != null);

    // The explicit awaiting-verification queue.
    try f.run(&.{ "list", "--state", "submitted" });
    try testing.expect(std.mem.find(u8, f.out.items, "builder self-report") != null);
    try f.run(&.{ "list", "--state", "claimed" });
    try testing.expect(std.mem.find(u8, f.out.items, "builder self-report") == null);

    // render: still in TODO.md (isRemaining), with the same distinct marker.
    try f.run(&.{"render"});
    try testing.expect(std.mem.find(u8, f.out.items, "[s]") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "builder self-report") != null);

    // next: NOT offered as available work — the frontier stays exactly
    // "genuinely ready", not inflated with an unverified submission.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "builder self-report") == null);
}

test "state claimed: the lease hides a task from next, shows its holder, and release returns it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "handed out" } });

    try f.run(&.{ "state", &a.text, "claimed", "--holder", "lane-3" });
    try testing.expectEqual(tracker.State.claimed, f.store.get(a).?.state);
    try testing.expect(std.mem.find(u8, f.out.items, "held by lane-3") != null);

    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "handed out") == null);
    try f.run(&.{ "list", "--state", "claimed" });
    try testing.expect(std.mem.find(u8, f.out.items, "[c] ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "(held by lane-3 since ") != null);
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "holder:   lane-3") != null);
    try f.run(&.{"render"});
    try testing.expect(std.mem.find(u8, f.out.items, "[c]") != null);
    try f.run(&.{ "list", "--json", "--state", "claimed" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"state\":\"claimed\"") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"holder\":\"lane-3\",\"lease_ts\":") != null);

    try f.run(&.{ "release", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "released from lane-3") != null);
    try testing.expectEqual(tracker.State.open, f.store.get(a).?.state);
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "handed out") != null);

    // Releasing again is a reported no-op, not an error.
    try f.run(&.{ "release", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "not claimed") != null);
}

test "state claimed: --holder is required (the hint names `submitted`) and only valid for claimed" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "t" } });

    try testing.expectEqual(cli.CliError.HolderRequired, f.runExpectErr(&.{ "state", &a.text, "claimed" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--holder") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "submitted") != null);
    try testing.expectEqual(tracker.State.open, f.store.get(a).?.state);

    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "state", &a.text, "done", "--holder", "x" }));
    try testing.expectEqual(tracker.State.open, f.store.get(a).?.state);
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "state", &a.text, "claimed", "extra", "--holder", "x" }));
}

test "state claimed: refused on any non-open task, with a hint naming `submitted`" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // claimed -> claimed: the lease is held (and the old completion habit).
    const held = mintId();
    try f.store.append(.{ .add = .{ .id = held, .title = "held" } });
    try f.run(&.{ "state", &held.text, "claimed", "--holder", "lane-1" });
    try testing.expectEqual(cli.CliError.ClaimRequiresOpen, f.runExpectErr(&.{ "state", &held.text, "claimed", "--holder", "lane-2" }));
    try testing.expect(std.mem.find(u8, f.out.items, "already claimed by lane-1") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "submitted") != null);
    try testing.expectEqualStrings("lane-1", f.store.get(held).?.holder.?);

    // submitted -> claimed: would silently pull it out of the verification queue.
    const sub = mintId();
    try f.store.append(.{ .add = .{ .id = sub, .title = "sub" } });
    try f.store.append(.{ .setState = .{ .id = sub, .state = .submitted } });
    try testing.expectEqual(cli.CliError.ClaimRequiresOpen, f.runExpectErr(&.{ "state", &sub.text, "claimed", "--holder", "lane-2" }));
    try testing.expect(std.mem.find(u8, f.out.items, "already submitted") != null);
    try testing.expectEqual(tracker.State.submitted, f.store.get(sub).?.state);

    // done/blocked -> claimed: only open work can be leased.
    for ([_]tracker.State{ .done, .blocked }) |st| {
        const id = mintId();
        try f.store.append(.{ .add = .{ .id = id, .title = "x" } });
        try f.store.append(.{ .setState = .{ .id = id, .state = st } });
        try testing.expectEqual(cli.CliError.ClaimRequiresOpen, f.runExpectErr(&.{ "state", &id.text, "claimed", "--holder", "lane-2" }));
        try testing.expect(std.mem.find(u8, f.out.items, "only an open task can be claimed") != null);
        try testing.expect(std.mem.find(u8, f.out.items, "submitted") != null);
        try testing.expectEqual(st, f.store.get(id).?.state);
    }
}

test "state over several ids: a clean batch writes N events; a mixed batch writes none and names every refusal" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    var ids: [4]tracker.Ulid = undefined;
    for (&ids) |*id| {
        id.* = mintId();
        try f.store.append(.{ .add = .{ .id = id.*, .title = "t" } });
    }
    const before = try support.logLen(f.tmp.dir);

    // Clean batch: one event per id, one line each, and the single-id output shape.
    try f.run(&.{ "state", &ids[0].text, &ids[1].text, "submitted" });
    try testing.expectEqual(tracker.State.submitted, f.store.get(ids[0]).?.state);
    try testing.expectEqual(tracker.State.submitted, f.store.get(ids[1]).?.state);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, " -> submitted\n"));
    const after_clean = try support.logLen(f.tmp.dir);
    {
        var sub = try f.tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        const bytes = try sub.readFileAlloc(io, tracker.store.log_name, alloc, .unlimited);
        defer alloc.free(bytes);
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes[before..], "\n"));
    }

    // Mixed batch for the lease: ids[0] and ids[1] are submitted (refused),
    // ids[2] and ids[3] are open (fine). Nothing may be written.
    try testing.expectEqual(cli.CliError.ClaimRequiresOpen, f.runExpectErr(&.{
        "state", &ids[2].text, &ids[0].text, &ids[3].text, &ids[1].text, "claimed", "--holder", "lane-1",
    }));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, "already submitted"));
    try testing.expect(std.mem.find(u8, f.out.items, "2 of 4 refused; nothing written") != null);
    try testing.expectEqual(after_clean, try support.logLen(f.tmp.dir));
    try testing.expectEqual(tracker.State.open, f.store.get(ids[2]).?.state);
    try testing.expectEqual(tracker.State.open, f.store.get(ids[3]).?.state);

    // Unresolvable ids refuse the batch too, and every bad one is reported.
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{
        "state", &ids[2].text, "ZZZZZZZZZZZZ", "YYYYYYYYYYYY", "done",
    }));
    try testing.expect(std.mem.find(u8, f.out.items, "ZZZZZZZZZZZZ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "YYYYYYYYYYYY") != null);
    try testing.expectEqual(after_clean, try support.logLen(f.tmp.dir));

    // A repeated id is written once.
    try f.run(&.{ "state", &ids[2].text, &ids[2].text, "done" });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, " -> done\n"));
    try testing.expectEqual(tracker.State.done, f.store.get(ids[2]).?.state);
}

test "state over several ids: a decision among them refuses the whole batch; a misplaced state word is usage" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const w = mintId();
    const d = mintId();
    try f.store.append(.{ .add = .{ .id = w, .title = "work" } });
    try f.store.append(.{ .add = .{ .id = d, .title = "fork" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    const before = try support.logLen(f.tmp.dir);
    try testing.expectEqual(error.DecisionNotWork, f.runExpectErr(&.{ "state", &w.text, &d.text, "submitted" }));
    try testing.expect(std.mem.find(u8, f.out.items, "DECISION") != null);
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try testing.expectEqual(tracker.State.open, f.store.get(w).?.state);

    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "state", &w.text, "done", &d.text }));
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "state", &w.text }));
}

test "state over several ids: one report covers bad ids, a bad state and transition refusals" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const d = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "work" } });
    try f.store.append(.{ .add = .{ .id = d, .title = "fork" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    const before = try support.logLen(f.tmp.dir);

    // A bad id does not hide the decision's refusal, and the summary counts both.
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "state", &a.text, "ZZZZZZ", &d.text, "submitted" }));
    try testing.expect(std.mem.find(u8, f.out.items, "ZZZZZZ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "DECISION") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "2 of 3 refused; nothing written") != null);

    // A bad id and a bad state are both named.
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "state", &a.text, "ZZZZZZ", "dnoe" }));
    try testing.expect(std.mem.find(u8, f.out.items, "ZZZZZZ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "'dnoe' is not a state") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "nothing written") != null);
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
}

test "release --holder releases exactly that holder's leases; a mismatched holder is refused" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    const d = mintId();
    for ([_]tracker.Ulid{ a, b, c, d }) |id| try f.store.append(.{ .add = .{ .id = id, .title = "t" } });
    try f.run(&.{ "state", &a.text, "claimed", "--holder", "lane-1" });
    try f.run(&.{ "state", &b.text, "claimed", "--holder", "lane-1" });
    try f.run(&.{ "state", &c.text, "claimed", "--holder", "lane-2" });
    try f.run(&.{ "state", &d.text, "claimed", "--holder", "lane-1" });
    try f.run(&.{ "state", &d.text, "submitted" });

    try testing.expectEqual(cli.CliError.LeaseHolderMismatch, f.runExpectErr(&.{ "release", &c.text, "--holder", "lane-1" }));
    try testing.expect(std.mem.find(u8, f.out.items, "held by lane-2, not lane-1") != null);
    try testing.expectEqual(tracker.State.claimed, f.store.get(c).?.state);

    try f.run(&.{ "release", "--holder", "lane-1" });
    try testing.expectEqual(tracker.State.open, f.store.get(a).?.state);
    try testing.expectEqual(tracker.State.open, f.store.get(b).?.state);
    try testing.expectEqual(tracker.State.claimed, f.store.get(c).?.state);
    try testing.expectEqual(tracker.State.submitted, f.store.get(d).?.state);

    try f.run(&.{ "release", "--holder", "lane-1" });
    try testing.expect(std.mem.find(u8, f.out.items, "nothing claimed by lane-1") != null);

    try f.run(&.{ "release", &c.text, "--holder", "lane-2" });
    try testing.expectEqual(tracker.State.open, f.store.get(c).?.state);

    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{"release"}));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "release", &a.text, &b.text }));
}

// ----------------------------------------------------------- TRK_READONLY gate

// The minimal argv that exercises each way the verb table says a command
// writes: one per `mutates` verb, per `mutating_subcommands` entry, per
// `mutating_flags` entry. A mutating flag sits AFTER another flag, so a gate
// that only looks at the first argument cannot pass. The test below derives
// the expected length from `Cli.verbs`, so a new writer cannot be left out.
test "read_only refuses every mutating verb cleanly and mutates nothing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    const before = f.store.count();
    const log_before = try support.logLen(f.tmp.dir);
    f.c.read_only = true;

    // Derived from the table: every mutating verb, subcommand and flag has a case.
    var expected: usize = 0;
    for (cli.Cli.verbs) |v| {
        if (v.mutates) expected += 1;
        expected += v.mutating_subcommands.len + v.mutating_flags.len;
    }
    const aid: []const u8 = &a.text;
    const cases = [_][]const []const u8{
        &.{ "init", "--force" },
        &.{ "add", "T" },
        &.{ "dep", aid, "--needs", aid },
        &.{ "undep", aid, "--needs", aid },
        &.{ "in", aid, aid },
        &.{ "unin", aid, aid },
        &.{ "arc", aid },
        &.{ "decision", "Q" },
        &.{"migrate-decisions"},
        &.{"migrate-arcs"},
        &.{"migrate-shorts"},
        &.{ "state", aid, "done" },
        &.{ "release", aid },
        &.{"render"},
        &.{"compact"},
        &.{"archive"},
        &.{ "edit", aid, "--title", "X" },
        &.{ "rule", aid, "ruling" },
        &.{ "doc", "set", "d1", "path.md" },
        &.{ "doc", "unset", "d1" },
        &.{ "config", "set", "k", "v" },
        &.{ "config", "unset", "k" },
        &.{ "tombstones", "--json", "--rebuild" },
    };
    try testing.expectEqual(expected, cases.len);
    for (cli.Cli.verbs) |v| {
        const want: usize = v.mutating_subcommands.len + v.mutating_flags.len + @as(usize, if (v.mutates) 1 else 0);
        var have: usize = 0;
        for (cases) |args| {
            if (std.mem.eql(u8, args[0], v.name)) have += 1;
        }
        testing.expectEqual(want, have) catch |e| {
            std.debug.print("read-only cases for verb '{s}'\n", .{v.name});
            return e;
        };
    }

    for (cases) |args| {
        const e = f.runExpectErr(args);
        try testing.expectEqual(cli.CliError.ReadOnly, e);
        try testing.expect(std.mem.find(u8, f.out.items, "TRK_READONLY") != null);
    }
    try testing.expectEqual(before, f.store.count());
    try testing.expectEqual(log_before, try support.logLen(f.tmp.dir));
    try testing.expectEqualStrings("A", f.store.get(a).?.title); // untouched by the "edit" attempt
}

test "read_only does not block read verbs, --help, or doc list/resolve" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    f.c.read_only = true;

    try f.run(&.{"next"});
    try f.run(&.{"list"});
    try f.run(&.{ "show", &a.text });
    try f.run(&.{ "tree", &a.text });
    try f.run(&.{"log"});
    try f.run(&.{ "doc", "list" });
    // Unregistered -> the normal NoSuchId error, NOT ReadOnly: proves the gate
    // let it through to cmdDocResolve rather than blocking it.
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "doc", "resolve", "d1" }));
    try f.run(&.{ "add", "--help" }); // help routes BEFORE the read_only gate
    try testing.expect(std.mem.find(u8, f.out.items, "trk add") != null);
}

// ----------------------------------------------------------- prefix resolution

test "prefix resolution: an EXACT frozen short resolves even when longer shorts extend it (01M2Y2JV5)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The measured shape: one task froze a 9-char short, and three later
    // mints froze 10-char shorts extending it.
    const a = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const b = try ulid.parse("0123456789BBCDEFGHJKMNPQRS");
    const c = try ulid.parse("0123456789CBCDEFGHJKMNPQRS");
    const g = try ulid.parse("01234567ZZZZCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = a, .title = "Exact", .short = "012345678" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "LongerB", .short = "0123456789B" } });
    try f.store.append(.{ .add = .{ .id = c, .title = "LongerC", .short = "0123456789C" } });
    // A task whose frozen short is exact but whose id the prefix would ALSO
    // match: the exact tier alone must pick it.
    try f.store.append(.{ .add = .{ .id = g, .title = "Other", .short = "01234567Z" } });

    // POSITIVE: the printed short resolves to the task that printed it — in
    // either case, since prefixes are case-insensitive too.
    try f.run(&.{ "state", "012345678", "done" });
    try testing.expectEqual(tracker.State.done, f.store.get(a).?.state);
    try testing.expectEqual(tracker.State.open, f.store.get(b).?.state);
    try f.run(&.{ "state", "0123456789b", "blocked" });
    try testing.expectEqual(tracker.State.blocked, f.store.get(b).?.state);

    // NEGATIVE: prefix extension is untouched — a prefix that is nobody's
    // frozen short is still ambiguous, and still lists every candidate.
    const e = f.runExpectErr(&.{ "state", "0123456", "done" });
    try testing.expectEqual(cli.CliError.AmbiguousId, e);
    try testing.expect(std.mem.find(u8, f.out.items, "Exact") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "LongerC") != null);

    // NEGATIVE: two tasks freezing the SAME short (parallel mints) stay
    // ambiguous — the exact tier never picks one arbitrarily.
    const d = try ulid.parse("0123456789CCCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = d, .title = "TwinC", .short = "0123456789C" } });
    try testing.expectEqual(cli.CliError.AmbiguousId, f.runExpectErr(&.{ "state", "0123456789C", "done" }));
}

test "prefix resolution: a COMPACTED task's exact short names the tombstone, not a live task extending it (01M2Y2JV5)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const live = try ulid.parse("0123456789BBCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated work", .short = "012345678" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    try f.store.append(.{ .add = .{ .id = live, .title = "later mint", .short = "0123456789B" } });

    // Before the tier, the unique live prefix match silently answered with
    // `live` — a different task than the one the short was printed for.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", "012345678" }));
    try testing.expect(std.mem.find(u8, f.out.items, "graduated work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "later mint") == null);
    // A write through it refuses rather than landing on `live`.
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "state", "012345678", "done" }));
    try testing.expectEqual(tracker.State.open, f.store.get(live).?.state);
    // The live task's own short still resolves.
    try f.run(&.{ "state", "0123456789B", "done" });
    try testing.expectEqual(tracker.State.done, f.store.get(live).?.state);

    // Same tier inside the tombstone index: a second compacted task whose
    // short extends the first must not make the first's short ambiguous.
    const gone2 = try ulid.parse("0123456789CBCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = gone2, .title = "second graduate", .short = "0123456789C" } });
    try f.store.append(.{ .setState = .{ .id = gone2, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", "012345678" }));
    try testing.expect(std.mem.find(u8, f.out.items, "graduated work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "second graduate") == null);
}

test "prefix resolution: unique resolves, ambiguous errors with candidates" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Two ids sharing a long common prefix so a short prefix is ambiguous.
    // mintAt with same ms differs only in the random tail; but the random tail
    // is the *low* bits, so the top chars (timestamp) collide. Construct two
    // ids that share the first 10 chars by parsing crafted text.
    var ta: [ulid.len]u8 = ("0123456789ABCDEFGHJKMNPQRS").*;
    var tb: [ulid.len]u8 = ("0123456789ABCDEFGHJKMNPQRT").*; // differs at last char
    const a = try ulid.parse(&ta);
    const b = try ulid.parse(&tb);
    try f.store.append(.{ .add = .{ .id = a, .title = "Alpha" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "Beta" } });
    _ = &ta;
    _ = &tb;

    // A short shared prefix is ambiguous.
    const e = f.runExpectErr(&.{ "state", "012345", "done" });
    try testing.expectEqual(cli.CliError.AmbiguousId, e);
    try testing.expect(std.mem.find(u8, f.out.items, "ambiguous") != null);
    // Both candidate titles listed.
    try testing.expect(std.mem.find(u8, f.out.items, "Alpha") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Beta") != null);

    // The full id of `a` resolves uniquely.
    try f.run(&.{ "state", &a.text, "done" });
    try testing.expectEqual(tracker.State.done, f.store.get(a).?.state);

    // A prefix that uniquely picks b (the differing last chars) resolves.
    try f.run(&.{ "state", "0123456789ABCDEFGHJKMNPQRT", "blocked" });
    try testing.expectEqual(tracker.State.blocked, f.store.get(b).?.state);
}

test "no-match prefix errors cleanly on empty and single-task stores" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    // Empty store.
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "state", "ABCDEF", "done" }));
    // Single task: a non-matching prefix still errors clean.
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Only" } });
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "state", "ZZZZZZ", "done" }));
    // shortId on a single-task store returns the min-length prefix and resolves.
    var sbuf: [ulid.len]u8 = undefined;
    const sid = try f.c.shortId(a, &sbuf);
    try testing.expectEqual(@as(usize, cli.min_short), sid.len);
    try f.run(&.{ "state", sid, "done" });
    try testing.expectEqual(tracker.State.done, f.store.get(a).?.state);
}

test "shortId returns an unambiguous prefix" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const b = try ulid.parse("0123456789ABCDEFGHJKMNPQRT");
    try f.store.append(.{ .add = .{ .id = a } });
    try f.store.append(.{ .add = .{ .id = b } });
    var sbuf: [ulid.len]u8 = undefined;
    const sa = try f.c.shortId(a, &sbuf);
    // Must be long enough to distinguish a from b (full 26 here since they share
    // 25 chars), and must resolve back to exactly a.
    const resolved = try f.c.resolve(sa);
    try testing.expect(resolved.eql(a));
}

test "shortId for a compacted id with no frozen short never prints a prefix a live task answers to" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const live = try ulid.parse("0123456789BBCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    try f.store.append(.{ .add = .{ .id = live, .title = "live sibling" } });

    var sbuf: [ulid.len]u8 = undefined;
    const sid = try f.c.shortId(gone, &sbuf);
    // Shares 10 chars with the live id, so the print must extend past them.
    try testing.expect(sid.len > 10);
    try testing.expect(!std.mem.startsWith(u8, &live.text, sid));
    // A live id still prints its own (shorter) prefix.
    var lbuf: [ulid.len]u8 = undefined;
    const lsid = try f.c.shortId(live, &lbuf);
    try testing.expectEqual(@as(usize, cli.min_short), lsid.len);
}

// ----------------------------------------------------------- short-id stability (frozen shorts)

test "add mints and freezes a persisted short id (>= min_short_mint), returned verbatim by shortId" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{ "add", "New" });
    const ids = try f.store.allIds(alloc);
    defer alloc.free(ids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    const t = f.store.get(ids[0]).?;
    try testing.expect(t.short != null);
    // No collisions in a fresh store -> exactly the mint floor.
    try testing.expectEqual(@as(usize, cli.min_short_mint), t.short.?.len);

    var buf: [ulid.len]u8 = undefined;
    const displayed = try f.c.shortId(ids[0], &buf);
    try testing.expectEqualStrings(t.short.?, displayed);
}

test "a task added directly to the store (no mint) has no frozen short — the back-compat path" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Legacy" } });
    try testing.expect(f.store.get(a).?.short == null);
}

test "THE PRODUCTION BUG: a minted short survives add/drop churn + compact byte-identical" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Mint the task whose short we track.
    try f.run(&.{ "add", "Keep me" });
    const kept = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
    var buf1: [ulid.len]u8 = undefined;
    const short_before = try alloc.dupe(u8, try f.c.shortId(kept, &buf1));
    defer alloc.free(short_before);

    // Churn: mint + drop a bunch of siblings. This is exactly the shape that
    // used to shrink the live id set and shorten `kept`'s dynamically-computed
    // prefix out from under it.
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        try f.run(&.{ "add", "churn" });
        const cid = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
        try f.run(&.{ "state", &cid.text, "dropped" });
    }

    // Compact: GCs the dropped churn tasks, shrinking the live id set (the
    // exact trigger of the production incident).
    try f.run(&.{"compact"});

    var buf2: [ulid.len]u8 = undefined;
    try testing.expectEqualStrings(short_before, try f.c.shortId(kept, &buf2));

    // Byte-identical across an on-disk reopen too — this is what actually
    // exercises `serializeState`'s rewrite of the `add` event, the exact spot
    // the bug bit (the short was silently dropped/recomputed on compact).
    {
        var reopened = Store.open(alloc, io, f.tmp.dir);
        defer reopened.deinit();
        try reopened.load();
        const t = reopened.get(kept).?;
        try testing.expect(t.short != null);
        try testing.expectEqualStrings(short_before, t.short.?);
    }
}

test "mintShortId: collision with an EXISTING id extends only the NEW candidate; the existing id is untouched" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Two crafted ids sharing their first 10 characters — well past
    // min_short_mint (9), so a naive 9-char mint would collide.
    const a = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const b = try ulid.parse("0123456789ABCDEFGHJKMNPQRT");
    try f.store.append(.{ .add = .{ .id = a, .title = "Existing" } });

    var buf: [ulid.len]u8 = undefined;
    const mint_short = try f.c.mintShortId(b, &buf);
    try testing.expect(mint_short.len > 10); // extended past the shared prefix
    try testing.expectEqualStrings(b.text[0..mint_short.len], mint_short);

    // One-sided: `a` (the already-present id) is never touched by minting `b`.
    try testing.expect(f.store.get(a).?.short == null);
}

test "migrate-shorts: freezes every un-frozen task at its CURRENT short; idempotent; then survives compact" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // A pre-existing (legacy) repo: tasks added directly, bypassing cmdAdd's
    // mint-time freeze — exactly what every task minted before this feature
    // shipped looks like.
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Alpha" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "Beta" } });

    var buf: [ulid.len]u8 = undefined;
    const a_before = try alloc.dupe(u8, try f.c.shortId(a, &buf));
    defer alloc.free(a_before);
    const b_before = try alloc.dupe(u8, try f.c.shortId(b, &buf));
    defer alloc.free(b_before);

    try f.run(&.{"migrate-shorts"});
    try testing.expect(std.mem.find(u8, f.out.items, "froze") != null);
    try testing.expectEqualStrings(a_before, f.store.get(a).?.short.?);
    try testing.expectEqualStrings(b_before, f.store.get(b).?.short.?);

    // Idempotent: a second run touches nothing.
    try f.run(&.{"migrate-shorts"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing to migrate") != null);

    // The whole point: churn + compact must not move a frozen short anymore.
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        try f.run(&.{ "add", "churn" });
        const cid = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
        try f.run(&.{ "state", &cid.text, "dropped" });
    }
    try f.run(&.{"compact"});
    try testing.expectEqualStrings(a_before, try f.c.shortId(a, &buf));
}

test "migrate-shorts WITHOUT --min never lengthens an already-frozen short, even a very short one" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A", .short = a.text[0..6] } });

    try f.run(&.{"migrate-shorts"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing to migrate") != null);
    try testing.expectEqualStrings(a.text[0..6], f.store.get(a).?.short.?);
}

test "every verb refuses an unknown flag as UnknownFlag, except the listed free-text exemptions" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const exempt = [_][]const u8{
        "config", // first token is a subcommand name, not a flag: an unknown one is UnknownCommand
        "doc", // same: `doc <set|unset|list|resolve>`
    };
    var bad: usize = 0;
    verbs: for (cli.Cli.verbs) |v| {
        for (exempt) |e| if (std.mem.eql(u8, e, v.name)) continue :verbs;
        const err = f.runExpectErr(&.{ v.name, "--definitely-bogus" });
        if (err != cli.CliError.UnknownFlag) {
            std.debug.print("verb '{s}' answered {s} to an unknown flag\n", .{ v.name, @errorName(err) });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "migrate-shorts --min outside min_short..ulid.len is a usage error naming both bounds, not a panic" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "A" } });
    const before = f.store.count();
    for ([_][]const u8{ "27", "5", "0" }) |bad| {
        try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "migrate-shorts", "--min", bad }));
        try testing.expect(std.mem.find(u8, f.out.items, "between 6 and 26") != null);
    }
    try testing.expectEqual(before, f.store.count());
    // The top of the range is a full id and is accepted.
    try f.run(&.{ "migrate-shorts", "--min", "26" });
}

test "migrate-shorts --min: lengthens an already-frozen short below n; leaves a long-enough one alone; freezes a never-frozen task at >= n too" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const short8 = mintId();
    const already_long = mintId();
    const never_frozen = mintId();
    try f.store.append(.{ .add = .{ .id = short8, .title = "Short8", .short = short8.text[0..8] } });
    try f.store.append(.{ .add = .{ .id = already_long, .title = "AlreadyLong", .short = already_long.text[0..9] } });
    try f.store.append(.{ .add = .{ .id = never_frozen, .title = "NeverFrozen" } });

    try f.run(&.{ "migrate-shorts", "--min", "9" });
    try testing.expect(std.mem.find(u8, f.out.items, "lengthened") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "froze") != null);

    // Lengthened past 8 -> at least 9, and still a genuine prefix of its own id.
    const s8 = f.store.get(short8).?.short.?;
    try testing.expect(s8.len >= 9);
    try testing.expectEqualStrings(short8.text[0..s8.len], s8);

    // Already long enough: untouched byte-for-byte (no spurious "lengthened" line for it).
    try testing.expectEqualStrings(already_long.text[0..9], f.store.get(already_long).?.short.?);
    try testing.expect(std.mem.find(u8, f.out.items, "AlreadyLong") == null);

    // A never-frozen task is frozen at >= --min too (not the legacy floor of 6).
    const nf = f.store.get(never_frozen).?.short.?;
    try testing.expect(nf.len >= 9);
}

test "migrate-shorts --min: collision-checks the repair, extending past a sibling's shared prefix" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Two ids sharing their first 25 characters (differ only at the last char).
    const a = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const b = try ulid.parse("0123456789ABCDEFGHJKMNPQRT");
    // `a` was migrated bare before (frozen at the legacy floor); `b` never frozen.
    try f.store.append(.{ .add = .{ .id = a, .title = "A", .short = a.text[0..6] } });
    try f.store.append(.{ .add = .{ .id = b, .title = "B" } });

    try f.run(&.{ "migrate-shorts", "--min", "9" });

    const sa = f.store.get(a).?.short.?;
    const sb = f.store.get(b).?.short.?;
    // They share 25 of 26 chars, so only the FULL id distinguishes them.
    try testing.expectEqual(@as(usize, ulid.len), sa.len);
    try testing.expectEqual(@as(usize, ulid.len), sb.len);
    try testing.expectEqualStrings(a.text[0..sa.len], sa);
    try testing.expectEqualStrings(b.text[0..sb.len], sb);
}

test "migrate-shorts --min: idempotent — a second run at the same n touches nothing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "Legacy" } });

    try f.run(&.{ "migrate-shorts", "--min", "9" });
    try testing.expect(std.mem.find(u8, f.out.items, "froze") != null);

    try f.run(&.{ "migrate-shorts", "--min", "9" });
    try testing.expect(std.mem.find(u8, f.out.items, "nothing to migrate") != null);
}

test "migrate-shorts --min: missing value and unknown flags error cleanly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try testing.expectEqual(cli.CliError.MissingArgument, f.runExpectErr(&.{ "migrate-shorts", "--min" }));
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "migrate-shorts", "--nope" }));
}

// ----------------------------------------------------------- render projection

test "render: arcs, shared prereq under both, markers, determinism" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // 2 arcs, a shared prereq reachable by both, an arc-less task.
    const arc1 = mintId();
    const arc2 = mintId();
    const m1 = mintId();
    const m2 = mintId();
    const shared = mintId();
    const lone = mintId();
    // Titles to assert on.
    try f.store.append(.{ .add = .{ .id = arc1, .title = "Display arc" } });
    try f.store.append(.{ .add = .{ .id = arc2, .title = "Net arc" } });
    try f.store.append(.{ .add = .{ .id = m1, .title = "Member one" } });
    try f.store.append(.{ .add = .{ .id = m2, .title = "Member two" } });
    try f.store.append(.{ .add = .{ .id = shared, .title = "Shared prereq" } });
    try f.store.append(.{ .add = .{ .id = lone, .title = "Lonely task" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc1, .declared = true } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc2, .declared = true } });
    try f.store.append(.{ .in = .{ .task = m1, .arc = arc1, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = m2, .arc = arc2, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = m1, .to = shared } });
    try f.store.append(.{ .dep = .{ .from = m2, .to = shared } });

    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try f.c.renderMarkdown(&b1, false);

    // Arc headers present.
    try testing.expect(std.mem.find(u8, b1.items, "## Display arc") != null);
    try testing.expect(std.mem.find(u8, b1.items, "## Net arc") != null);
    // Arc-less section + the lone task.
    try testing.expect(std.mem.find(u8, b1.items, "## Arc-less") != null);
    try testing.expect(std.mem.find(u8, b1.items, "Lonely task") != null);
    // Shared prereq (open) appears under each arc.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, b1.items, "Shared prereq"));

    // Determinism: a second render is byte-identical.
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(alloc);
    try f.c.renderMarkdown(&b2, false);
    try testing.expectEqualStrings(b1.items, b2.items);
}

test "render: a task shared by two arcs is anchored once; the repeat links back, body once" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc1 = mintId();
    const arc2 = mintId();
    const m1 = mintId();
    const m2 = mintId();
    const shared = mintId();
    try f.store.append(.{ .add = .{ .id = arc1, .title = "First arc" } });
    try f.store.append(.{ .add = .{ .id = arc2, .title = "Second arc" } });
    try f.store.append(.{ .add = .{ .id = m1, .title = "Member one" } });
    try f.store.append(.{ .add = .{ .id = m2, .title = "Member two" } });
    try f.store.append(.{ .add = .{ .id = shared, .title = "Shared prereq", .body = "the shared body" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc1, .declared = true } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc2, .declared = true } });
    try f.store.append(.{ .in = .{ .task = m1, .arc = arc1, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = m2, .arc = arc2, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = m1, .to = shared } });
    try f.store.append(.{ .dep = .{ .from = m2, .to = shared } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // Still listed under both arcs...
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, b.items, "Shared prereq"));
    // ...but anchored + full exactly once, and linked back exactly once.
    var anchor_buf: [64]u8 = undefined;
    var link_buf: [64]u8 = undefined;
    var m1_buf: [64]u8 = undefined;
    const anchor = try std.mem.print(&anchor_buf, "<a id=\"{s}\"></a>", .{&shared.text});
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, b.items, anchor));
    const backlink = try std.mem.print(&link_buf, "](#{s})", .{&shared.text});
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, b.items, backlink));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, b.items, "the shared body"));
    // The anchored listing precedes the linked repeat (arc order is stable).
    try testing.expect(std.mem.find(u8, b.items, anchor).? < std.mem.find(u8, b.items, backlink).?);

    // A single-arc member gets neither anchor nor link.
    const m1_anchor = try std.mem.print(&m1_buf, "<a id=\"{s}\"></a>", .{&m1.text});
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, b.items, m1_anchor));

    // Determinism holds with anchors present.
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(alloc);
    try f.c.renderMarkdown(&b2, false);
    try testing.expectEqualStrings(b.items, b2.items);
}

test "render: a multi-line body folds into a <details>; a short one-liner stays inline" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const with = mintId();
    const short = mintId();
    const without = mintId();
    try f.store.append(.{ .add = .{ .id = with, .title = "Bodied task", .body = "first line\n\nsecond para\n" } });
    try f.store.append(.{ .add = .{ .id = short, .title = "Short task", .body = "one short line" } });
    try f.store.append(.{ .add = .{ .id = without, .title = "Bare task" } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // The disclosure: a blank line after the title bullet (so markdown doesn't
    // lazy-continue the title paragraph), the summary teaser = the body's first
    // line, a blank line after the opening tag (which is what puts the body back
    // into markdown parsing), the body lines 2-space indented with interior
    // blanks preserved, then a blank line and the 2-space-indented close (so the
    // disclosure stays inside the list item).
    try testing.expect(std.mem.find(u8, b.items, "Bodied task\n\n  <details><summary>first line</summary>\n\n" ++
        "  first line\n\n  second para\n\n  </details>\n\n") != null);

    // A short single-line body is left INLINE — a disclosure whose summary is
    // the whole body hides nothing.
    try testing.expect(std.mem.find(u8, b.items, "Short task\n\n  one short line\n\n") != null);
    // A body-less task stays a single line.
    try testing.expect(std.mem.find(u8, b.items, "Bare task\n") != null);
    try testing.expect(std.mem.find(u8, b.items, "Bare task\n\n  ") == null);
    // Exactly one disclosure in the whole projection, and it is balanced.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, b.items, "<details>"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, b.items, "</details>"));
}

test "render: an ARC ROOT's own body renders under its ## heading, undented" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The defect this pins (2026-08-26): an arc renders as a `## title (id)`
    // section rather than a bullet, so it never reached renderTaskBullet -- the
    // only place that had ever printed a body -- and its body was dropped
    // silently. Measured then: 37 of 304 open tasks with a substantive body had
    // that body appear NOWHERE in the projection, and the sampled ones were all
    // arc roots. Those are precisely the tasks whose body states a goal's
    // RATIONALE, so the omission hit the highest-value prose in the file.
    const arc = mintId();
    const member = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Bodied arc", .body = "why this arc exists\n\nand the forces on it\n" } });
    try f.store.append(.{ .add = .{ .id = member, .title = "Member task" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // The arc's body follows its heading and is NOT indented: a `##` section's
    // prose is document-level, so the 2-space list-item continuation prefix
    // would be meaningless at best and an indented code block at worst.
    const at = std.mem.find(u8, b.items, "## Bodied arc") orelse return error.NoArcHeading;
    const tail = b.items[at..];
    try testing.expect(std.mem.find(u8, tail, "<details><summary>why this arc exists</summary>") != null);
    try testing.expect(std.mem.find(u8, tail, "\nwhy this arc exists\n") != null);
    try testing.expect(std.mem.find(u8, tail, "\nand the forces on it\n") != null);
    // Undented: the body must NOT arrive with a bullet's continuation indent.
    try testing.expect(std.mem.find(u8, tail, "\n  why this arc exists") == null);
    // The member still renders after the arc's body, not before it.
    const body_at = std.mem.find(u8, tail, "why this arc exists").?;
    const member_at = std.mem.find(u8, tail, "Member task").?;
    try testing.expect(body_at < member_at);
}

test "render: an arc with zero renderable members is visibly marked, not a bare empty heading" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The recurring shape this pins (2026-08-27, 01M0ZC286): an arc whose only
    // member is done/dropped/archived (finished but the arc root never closed),
    // or that never had a slice filed at all, renders as `## title (id)` with
    // nothing under it -- indistinguishable from an omission. Two arcs here:
    // `empty` genuinely has no members at all; `finished` has one member, but
    // it is archived so nothing is left to render.
    const empty = mintId();
    const finished = mintId();
    const done_member = mintId();
    const populated = mintId();
    const open_member = mintId();
    try f.store.append(.{ .add = .{ .id = empty, .title = "Empty arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = empty, .declared = true } });

    try f.store.append(.{ .add = .{ .id = finished, .title = "Finished arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = finished, .declared = true } });
    try f.store.append(.{ .add = .{ .id = done_member, .title = "Done member" } });
    try f.store.append(.{ .in = .{ .task = done_member, .arc = finished, .seq = 0 } });
    try f.store.append(.{ .setState = .{ .id = done_member, .state = .archived } });

    try f.store.append(.{ .add = .{ .id = populated, .title = "Populated arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = populated, .declared = true } });
    try f.store.append(.{ .add = .{ .id = open_member, .title = "Open member" } });
    try f.store.append(.{ .in = .{ .task = open_member, .arc = populated, .seq = 0 } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    const marker = "*(no open members under this arc)*";
    const empty_at = std.mem.find(u8, b.items, "## Empty arc").?;
    const finished_at = std.mem.find(u8, b.items, "## Finished arc").?;
    const populated_at = std.mem.find(u8, b.items, "## Populated arc").?;

    // Both zero-renderable-member arcs carry the marker between their own
    // heading and the NEXT one.
    const empty_section = b.items[empty_at..finished_at];
    const finished_section = b.items[finished_at..populated_at];
    try testing.expect(std.mem.find(u8, empty_section, marker) != null);
    try testing.expect(std.mem.find(u8, finished_section, marker) != null);

    // The populated arc has a real member, so no marker, and the member's
    // title still renders.
    const populated_section = b.items[populated_at..];
    try testing.expect(std.mem.find(u8, populated_section, marker) == null);
    try testing.expect(std.mem.find(u8, populated_section, "Open member") != null);
}

test "render: a finished arc root with nothing pending has no section; a pending member keeps it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const done_arc = mintId();
    const archived_arc = mintId();
    const dropped_arc = mintId();
    const done_with_open = mintId();
    const open_member = mintId();
    const live_arc = mintId();
    const arcs = [_]struct { id: Ulid, title: []const u8, st: tracker.State }{
        .{ .id = done_arc, .title = "DoneArc", .st = .done },
        .{ .id = archived_arc, .title = "ArchivedArc", .st = .archived },
        .{ .id = dropped_arc, .title = "DroppedArc", .st = .dropped },
        .{ .id = done_with_open, .title = "DoneButPending", .st = .done },
    };
    for (arcs) |a| {
        try f.store.append(.{ .add = .{ .id = a.id, .title = a.title, .body = "arc rationale" } });
        try f.store.append(.{ .arcDeclare = .{ .id = a.id, .declared = true } });
        try f.store.append(.{ .setState = .{ .id = a.id, .state = a.st } });
    }
    try f.store.append(.{ .add = .{ .id = open_member, .title = "StillOpen" } });
    try f.store.append(.{ .in = .{ .task = open_member, .arc = done_with_open, .seq = 0 } });
    try f.store.append(.{ .add = .{ .id = live_arc, .title = "LiveArc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = live_arc, .declared = true } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    try testing.expect(std.mem.find(u8, b.items, "DoneArc") == null);
    try testing.expect(std.mem.find(u8, b.items, "ArchivedArc") == null);
    try testing.expect(std.mem.find(u8, b.items, "DroppedArc") == null);
    try testing.expect(std.mem.find(u8, b.items, "arc rationale\n\n*(no open") == null);
    // Pending work under a finished root is never orphaned.
    try testing.expect(std.mem.find(u8, b.items, "## DoneButPending") != null);
    try testing.expect(std.mem.find(u8, b.items, "StillOpen") != null);
    // An open, empty root still gets its marked section.
    try testing.expect(std.mem.find(u8, b.items, "## LiveArc") != null);
}

test "render: tags, doc refs and legacy line breaks cannot break the markdown" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const arc = mintId();
    // Legacy data: the write path refuses these now, but old logs may hold them.
    try f.store.append(.{ .add = .{ .id = a, .title = "line one\n# injected heading", .tags = &.{ "a<b", "x\n- y" } } });
    try f.store.append(.{ .docref = .{ .id = a, .doc_id = "d<oc", .section_id = "s\nec" } });
    try f.store.append(.{ .add = .{ .id = arc, .title = "arc\n## fake" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = a, .arc = arc, .seq = 0 } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    try testing.expect(std.mem.find(u8, b.items, "#a&lt;b") != null);
    try testing.expect(std.mem.find(u8, b.items, "<b") == null);
    try testing.expect(std.mem.find(u8, b.items, "(d&lt;oc#s ec)") != null);
    try testing.expect(std.mem.find(u8, b.items, "line one # injected heading #a&lt;b #x - y (d&lt;oc#s ec)\n") != null);
    try testing.expect(std.mem.find(u8, b.items, "\n# injected") == null);
    try testing.expect(std.mem.find(u8, b.items, "## arc ## fake  (") != null);
}

test "render: the <summary> teaser is cut at a word boundary and HTML-escaped" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{
        .id = t,
        .title = "Long-bodied task",
        .body = "needs a Foo<Bar> shim & a fallback before the loader resolves the vendored module\nmore",
    } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // Cut back to the last space before the 72-byte cap, ellipsis appended; `&`
    // and `<` entity-escaped, because inside <summary> the teaser is HTML, not
    // markdown — an unescaped `<` would be swallowed as a tag and eat the rest.
    try testing.expect(std.mem.find(u8, b.items, "  <details><summary>needs a Foo&lt;Bar> shim &amp; a fallback before the loader resolves the…</summary>\n") != null);
    // The raw, unescaped form never reaches the summary line.
    try testing.expect(std.mem.find(u8, b.items, "<summary>needs a Foo<Bar>") == null);
    // The body itself is still there in full, with its prose `<` escaped too
    // (01M3F4JTG) — `&` is left alone in the body.
    try testing.expect(std.mem.find(u8, b.items, "  needs a Foo&lt;Bar> shim & a fallback before the loader resolves the vendored module\n") != null);
}

test "render: a '<' in a body or title cannot open raw HTML that swallows later tasks (01M3F4JTG)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b_id = mintId();
    try f.store.append(.{ .add = .{
        .id = a,
        .title = "clipd <a path> title",
        .body = "path:\"<a path clipd can reach but the app itself cannot>\"\n" ++
            "spans keep `<T>` and ``a `<b>` c`` literal\n" ++
            "a span can cross `a line\nbreak <y>` and stay literal; \\<z> is already escaped\n" ++
            "\n" ++
            "an unmatched ` still escapes <x>\n" ++
            "\n" ++
            "```zig\n" ++
            "fn f(comptime T: type) Foo(<T>) {}\n" ++
            "# not a heading\n" ++
            "```\n" ++
            "after the fence <w>",
    } });
    try f.store.append(.{ .add = .{ .id = b_id, .title = "Second task" } });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try f.c.renderMarkdown(&out, false);
    const o = out.items;

    // The headline case: no raw `<a ` anywhere outside the anchors render emits.
    try testing.expect(std.mem.find(u8, o, "&lt;a path clipd can reach") != null);
    try testing.expect(std.mem.find(u8, o, "<a path") == null);
    try testing.expect(std.mem.find(u8, o, "clipd &lt;a path> title") != null);
    // Code spans (including a double-backtick one, and one crossing a line
    // break) pass through; an unmatched backtick does not shelter what follows.
    try testing.expect(std.mem.find(u8, o, "spans keep `<T>` and ``a `<b>` c`` literal\n") != null);
    try testing.expect(std.mem.find(u8, o, "an unmatched ` still escapes &lt;x>\n") != null);
    try testing.expect(std.mem.find(u8, o, "`a line\n  break <y>` and stay literal; \\<z> is already escaped\n") != null);
    // A fenced block is literal: neither `&lt;` nor the heading backslash.
    try testing.expect(std.mem.find(u8, o, "  fn f(comptime T: type) Foo(<T>) {}\n  # not a heading\n  ```\n") != null);
    try testing.expect(std.mem.find(u8, o, "  after the fence &lt;w>\n") != null);
    // The next task is still its own bullet.
    try testing.expect(std.mem.find(u8, o, "Second task\n") != null);
}

test "archive: a '<' in a changelog title or ruling is escaped the same way (01M3F4JTG)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = mintId();
    const d = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "support <a path> args" } });
    try f.store.append(.{ .add = .{ .id = d, .title = "which <T>?", .body = "RULED: use `<T>`, not <U>" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });

    try f.run(&.{ "archive", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "- support &lt;a path> args") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "- **which &lt;T>?**\n  RULED: use `<T>`, not &lt;U>\n") != null);
}

test "render: the <summary> teaser never splits a UTF-8 code point" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // 71 ASCII bytes, then a 2-byte code point straddling the 72-byte cap, and
    // no space anywhere (so the word-boundary backoff can't mask the bug).
    const filler: [71]u8 = @splat('x');
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "Wide task", .body = filler ++ "étail" } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    try testing.expect(std.unicode.utf8ValidateSlice(b.items));
    try testing.expect(std.mem.find(u8, b.items, "<summary>" ++ filler ++ "…</summary>") != null);
}

test "render: arc seq renders as (seq N), never bare [N]; seq 0 is omitted entirely" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const default_seq = mintId(); // seq 0 (default) -> omitted entirely
    const ordered = mintId(); // seq 2 -> "(seq 2)"
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc" } });
    try f.store.append(.{ .add = .{ .id = default_seq, .title = "Default seq task" } });
    try f.store.append(.{ .add = .{ .id = ordered, .title = "Ordered task" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = default_seq, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = ordered, .arc = arc, .seq = 2 } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // No bare `[N]` anywhere — that's the broken-markdown-link shape (a bare
    // `[0]`/`[2]` is unresolved reference-link syntax and renders as an empty
    // or broken anchor).
    try testing.expect(std.mem.find(u8, b.items, "[0]") == null);
    try testing.expect(std.mem.find(u8, b.items, "[2]") == null);
    // A genuine non-zero seq uses a parenthesized, non-link form.
    try testing.expect(std.mem.find(u8, b.items, "(seq 2)") != null);
    // seq 0 renders the ABSENCE of ordering — omitted, not "(seq 0)".
    try testing.expect(std.mem.find(u8, b.items, "(seq 0)") == null);
    try testing.expect(std.mem.find(u8, b.items, "Default seq task") != null);
}

test "render: the repeat-listing (shared task) also uses (seq N), never bare [N]" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc1 = mintId();
    const arc2 = mintId();
    const shared = mintId();
    try f.store.append(.{ .add = .{ .id = arc1, .title = "Arc one" } });
    try f.store.append(.{ .add = .{ .id = arc2, .title = "Arc two" } });
    try f.store.append(.{ .add = .{ .id = shared, .title = "Shared" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc1, .declared = true } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc2, .declared = true } });
    try f.store.append(.{ .in = .{ .task = shared, .arc = arc1, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = shared, .arc = arc2, .seq = 5 } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    try testing.expect(std.mem.find(u8, b.items, "[5]") == null);
    try testing.expect(std.mem.find(u8, b.items, "(seq 5)") != null);
}

test "render: a body line starting with # cannot hijack the heading outline; a leading - list still renders" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const hazard = mintId();
    const listy = mintId();
    try f.store.append(.{ .add = .{
        .id = hazard,
        .title = "Hazard task",
        .body = "intro\n# 01KWXRWA pm spawn fail phase=spawn.commit_refused\n## also heading-shaped\nparagraph\n---\nafter dashes\n===\nafter equals",
    } });
    try f.store.append(.{ .add = .{
        .id = listy,
        .title = "List task",
        .body = "- first item\n- second item",
    } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // ATX-shaped lines: escaped (a literal backslash breaks heading parsing),
    // and critically NO unescaped `#`/`##` starts a body line.
    try testing.expect(std.mem.find(u8, b.items, "  \\# 01KWXRWA") != null);
    try testing.expect(std.mem.find(u8, b.items, "  \\## also heading-shaped") != null);
    try testing.expect(std.mem.find(u8, b.items, "\n# 01KWXRWA") == null);
    try testing.expect(std.mem.find(u8, b.items, "\n## also heading-shaped") == null);

    // Setext-underline-shaped lines (a line of only `-` or only `=`, which
    // would retroactively turn the PRECEDING line into an H1/H2): also escaped.
    try testing.expect(std.mem.find(u8, b.items, "  \\---\n") != null);
    try testing.expect(std.mem.find(u8, b.items, "\n---\n") == null);
    try testing.expect(std.mem.find(u8, b.items, "  \\===\n") != null);
    try testing.expect(std.mem.find(u8, b.items, "\n===\n") == null);

    // A leading `-` LIST (dash + space + content) is untouched — still a list.
    try testing.expect(std.mem.find(u8, b.items, "  - first item\n") != null);
    try testing.expect(std.mem.find(u8, b.items, "  - second item\n") != null);
}

test "render: an INDENTED body line starting with # also cannot hijack the heading outline (production shape)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The exact production shape: the body line itself carries 2 leading
    // spaces (e.g. a quoted/continuation line), which lands under the
    // render's OWN 2-space bullet indent — 4 total leading spaces before the
    // `#`. Column-0 checking alone misses this (line[0] is a space, not '#').
    const hazard = mintId();
    try f.store.append(.{ .add = .{
        .id = hazard,
        .title = "Hazard task",
        .body = "intro\n  # 01KWXRWA pm spawn fail phase=spawn.commit_refused\n  --- \n  ---\nmore",
    } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);

    // Escaped right before the `#` — the ORIGINAL 2-space line indent plus the
    // render's own 2-space indent are both preserved verbatim, so it still
    // reads naturally as indented plain text; only the hazard char is escaped.
    try testing.expect(std.mem.find(u8, b.items, "    \\# 01KWXRWA") != null);
    // No unescaped `#` starts anywhere on that line, at any indent.
    try testing.expect(std.mem.find(u8, b.items, "  # 01KWXRWA") == null);

    // An indented setext-shaped line (only `-`, ignoring surrounding
    // whitespace) is escaped the same way.
    try testing.expect(std.mem.find(u8, b.items, "    \\---\n") != null);
    try testing.expect(std.mem.find(u8, b.items, "  ---\n") == null);
}

test "render: strict — done/archived excluded, open/blocked shown" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const o = mintId();
    const bl = mintId();
    const dn = mintId();
    const ar = mintId();
    try f.store.append(.{ .add = .{ .id = o, .title = "OPEN item" } });
    try f.store.append(.{ .add = .{ .id = bl, .title = "BLOCKED item" } });
    try f.store.append(.{ .add = .{ .id = dn, .title = "DONE item" } });
    try f.store.append(.{ .add = .{ .id = ar, .title = "ARCHIVED item" } });
    try f.store.append(.{ .setState = .{ .id = bl, .state = .blocked } });
    try f.store.append(.{ .setState = .{ .id = dn, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = ar, .state = .archived } });

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try f.c.renderMarkdown(&b, false);
    try testing.expect(std.mem.find(u8, b.items, "OPEN item") != null);
    try testing.expect(std.mem.find(u8, b.items, "BLOCKED item") != null);
    try testing.expect(std.mem.find(u8, b.items, "DONE item") == null);
    try testing.expect(std.mem.find(u8, b.items, "ARCHIVED item") == null);
}

test "archive: emits done bullets, flips to archived, dedups, list hides archived" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "shipped feature", .tags = &.{"wm"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "also shipped" } });
    try f.store.append(.{ .add = .{ .id = c, .title = "still open" } });
    try f.store.append(.{ .setState = .{ .id = a, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = b, .state = .done } });

    // --dry-run: emits bullets, archives nothing.
    try f.run(&.{ "archive", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "- shipped feature #wm") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "- also shipped") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "still open") == null);
    try testing.expectEqual(tracker.State.done, f.store.get(a).?.state); // not flipped

    // Real archive (filtered to one): emits it, flips only it to archived.
    try f.run(&.{ "archive", "feature" });
    try testing.expect(std.mem.find(u8, f.out.items, "- shipped feature") != null);
    try testing.expectEqual(tracker.State.archived, f.store.get(a).?.state);
    try testing.expectEqual(tracker.State.done, f.store.get(b).?.state); // untouched

    // Structural dedup: a is archived, so a second archive won't re-emit it.
    try f.run(&.{ "archive", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "shipped feature") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "also shipped") != null);

    // list hides archived by default, reveals with --state archived.
    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "shipped feature") == null);
    try f.run(&.{ "list", "--state", "archived" });
    try testing.expect(std.mem.find(u8, f.out.items, "shipped feature") != null);

    // Nothing left in the done queue once the rest is archived.
    try f.run(&.{"archive"});
    try f.run(&.{ "archive", "--dry-run" });
    try testing.expectEqualStrings("(no done tasks to archive)\n", f.out.items);
}

// ----------------------------------------------------------- tree

test "tree: diamond DAG prints D once expanded + once as seen, never loops" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // A needs B and C; B and C both need D (the diamond).
    const a = mintId();
    const b = mintId();
    const c = mintId();
    const d = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A top" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "B left" } });
    try f.store.append(.{ .add = .{ .id = c, .title = "C right" } });
    try f.store.append(.{ .add = .{ .id = d, .title = "D base" } });
    try f.store.append(.{ .dep = .{ .from = a, .to = b } });
    try f.store.append(.{ .dep = .{ .from = a, .to = c } });
    try f.store.append(.{ .dep = .{ .from = b, .to = d } });
    try f.store.append(.{ .dep = .{ .from = c, .to = d } });

    f.out.clearRetainingCapacity();
    const buf = f.out;
    try f.c.renderTree(a); // must terminate

    // D base appears exactly twice (once expanded, once as "seen").
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, buf.items, "D base"));
    // Exactly one "seen" annotation (the second D path).
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, buf.items, "seen"));
    // Connectors present.
    try testing.expect(std.mem.find(u8, buf.items, "\u{251c}\u{2500}") != null or // ├─
        std.mem.find(u8, buf.items, "\u{2514}\u{2500}") != null); // └─
    // Root line is A top with no connector at column 0.
    try testing.expect(std.mem.startsWith(u8, buf.items, "[ ] "));
    try testing.expect(std.mem.find(u8, buf.items, "A top") != null);
}

test "tree rooted at an arc nests its members" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const m = mintId();
    const pre = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "The Arc" } });
    try f.store.append(.{ .add = .{ .id = m, .title = "Member" } });
    try f.store.append(.{ .add = .{ .id = pre, .title = "Prereq" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = m, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = m, .to = pre } });

    f.out.clearRetainingCapacity();
    const buf = f.out;
    try f.c.renderTree(arc);
    try testing.expect(std.mem.find(u8, buf.items, "The Arc") != null);
    try testing.expect(std.mem.find(u8, buf.items, "Member") != null);
    try testing.expect(std.mem.find(u8, buf.items, "Prereq") != null);
}

test "tree <id>: an arc reached as a prereq lists only its prereqs, never its members (single-root text)" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const root = mintId();
    const arc = mintId();
    const m = mintId();
    const q = mintId();
    try f.store.append(.{ .add = .{ .id = root, .title = "Root task" } });
    try f.store.append(.{ .add = .{ .id = arc, .title = "Needed arc" } });
    try f.store.append(.{ .add = .{ .id = m, .title = "Arc member" } });
    try f.store.append(.{ .add = .{ .id = q, .title = "Arc prereq" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = m, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = root, .to = arc } });
    try f.store.append(.{ .dep = .{ .from = arc, .to = q } });

    f.out.clearRetainingCapacity();
    try f.c.renderTree(root);
    var b0: [ulid.len]u8 = undefined;
    var b1: [ulid.len]u8 = undefined;
    var b2: [ulid.len]u8 = undefined;
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    try want.print(testing.allocator, "{s} {s} Root task\n\u{2514}\u{2500} {s} {s} Needed arc\n   \u{2514}\u{2500} {s} {s} Arc prereq\n", .{
        f.c.markerFor(root, .open), try f.c.shortId(root, &b0),
        f.c.markerFor(arc, .open),  try f.c.shortId(arc, &b1),
        f.c.markerFor(q, .open),    try f.c.shortId(q, &b2),
    });
    try testing.expectEqualStrings(want.items, f.out.items);
}

test "tree <id> --json: an arc reached as a prereq lists only its prereqs, never its members (single-root parity)" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const root = mintId();
    const arc = mintId();
    const m = mintId();
    const q = mintId();
    try f.store.append(.{ .add = .{ .id = root, .title = "Root task" } });
    try f.store.append(.{ .add = .{ .id = arc, .title = "Needed arc" } });
    try f.store.append(.{ .add = .{ .id = m, .title = "Arc member" } });
    try f.store.append(.{ .add = .{ .id = q, .title = "Arc prereq" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = m, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = root, .to = arc } });
    try f.store.append(.{ .dep = .{ .from = arc, .to = q } });

    try f.run(&.{ "tree", &root.text, "--json" });
    var b0: [ulid.len]u8 = undefined;
    var b1: [ulid.len]u8 = undefined;
    var b2: [ulid.len]u8 = undefined;
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    try want.print(testing.allocator, "{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":\"Root task\",\"state\":\"open\",\"children\":[" ++
        "{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":\"Needed arc\",\"state\":\"open\",\"via\":\"needs\"," ++
        "\"arc\":true,\"standing\":false,\"drained\":false,\"progress\":{{\"done\":0,\"total\":1}},\"compacted_count\":0,\"parents\":[],\"children\":[" ++
        "{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":\"Arc prereq\",\"state\":\"open\",\"via\":\"needs\",\"children\":[]}}" ++
        "]}}],\"compacted_members\":[]}}\n", .{
        &root.text, try f.c.shortId(root, &b0),
        &arc.text,  try f.c.shortId(arc, &b1),
        &q.text,    try f.c.shortId(q, &b2),
    });
    try testing.expectEqualStrings(want.items, f.out.items);
}

// ----------------------------------------------------------- next / list

test "next prints ready tasks; dep cycle rejected cleanly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    // Titles no id can spell: ids are Crockford base32 uppercase, so a lone "A"/"B" could match one.
    try f.store.append(.{ .add = .{ .id = a, .title = "first ready task" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "second ready task" } });
    try f.run(&.{"next"});
    // Both ready (no prereqs).
    try testing.expect(std.mem.find(u8, f.out.items, "first ready task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "second ready task") != null);

    // dep a->b, then b->a closes a cycle -> clean DependencyCycle.
    try f.run(&.{ "dep", &a.text, "--needs", &b.text });
    const e = f.runExpectErr(&.{ "dep", &b.text, "--needs", &a.text });
    try testing.expectEqual(cli.CliError.DependencyCycle, e);
    try testing.expect(std.mem.find(u8, f.out.items, "cycle") != null);
}

// ------------------------------------------- self-wait (arc-membership cycle)
//
// A `needs` cycle isn't the only way a task can end up waiting on itself: an
// arc's own completion structurally depends on every DIRECT member finishing
// (it's never offered as the close-out prompt until drained), so a task that
// `needs` an arc it is itself a (direct or transitive) member of can never
// become ready — the arc can't finish while the member is open, and the
// member can't finish until the arc does. `dep`/`in` both reject whichever
// side would CLOSE that loop; see store.zig's `append`/`combinedReaches`.

test "dep: a task needing its own arc is rejected (self-wait, direct)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc root" } });
    try f.store.append(.{ .add = .{ .id = t, .title = "Member" } });
    try f.run(&.{ "arc", &arc.text });
    try f.run(&.{ "in", &t.text, &arc.text });

    // t is a direct member of arc; t needing arc closes the loop.
    const e = f.runExpectErr(&.{ "dep", &t.text, "--needs", &arc.text });
    try testing.expectEqual(cli.CliError.DependencyCycle, e);
    try testing.expect(std.mem.find(u8, f.out.items, "wait on itself forever") != null);
}

test "in: joining an arc a task already (transitively) needs is rejected (self-wait, mirror)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc root" } });
    try f.store.append(.{ .add = .{ .id = t, .title = "Member" } });
    try f.run(&.{ "arc", &arc.text });
    // t needs the arc BEFORE ever being a member of it — fine on its own,
    // since arc isn't yet a container t belongs to.
    try f.run(&.{ "dep", &t.text, "--needs", &arc.text });

    // Making t a direct member NOW closes the exact same loop from the
    // other side: `dep`/`in` must be mirror-rejected, not just `dep`.
    const e = f.runExpectErr(&.{ "in", &t.text, &arc.text });
    try testing.expectEqual(cli.CliError.DependencyCycle, e);
    try testing.expect(std.mem.find(u8, f.out.items, "wait on itself forever") != null);
}

test "dep: a legitimate cross-arc prereq is still accepted (over-rejection guard)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc_x = mintId();
    const arc_y = mintId();
    const tx = mintId();
    const ty = mintId();
    try f.store.append(.{ .add = .{ .id = arc_x, .title = "Arc X" } });
    try f.store.append(.{ .add = .{ .id = arc_y, .title = "Arc Y" } });
    try f.store.append(.{ .add = .{ .id = tx, .title = "Task in X" } });
    try f.store.append(.{ .add = .{ .id = ty, .title = "Task in Y" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc_x, .declared = true } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc_y, .declared = true } });
    try f.store.append(.{ .in = .{ .task = tx, .arc = arc_x, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = ty, .arc = arc_y, .seq = 0 } });

    // A task in arc X needing a task in an UNRELATED arc Y is normal
    // cross-arc ordering — must NOT be flagged as self-wait.
    try f.run(&.{ "dep", &tx.text, "--needs", &ty.text });
    try testing.expect(std.mem.find(u8, f.out.items, "now needs") != null);

    // Needing the whole of arc Y wholesale is likewise normal: tx is not a
    // member of Y, so there's no loop to close.
    try f.run(&.{ "dep", &tx.text, "--needs", &arc_y.text });
    try testing.expect(std.mem.find(u8, f.out.items, "now needs") != null);
}

test "list filters by tag, state, and word" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "fix the kernel", .tags = &.{"wm"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "write docs" } });
    try f.store.append(.{ .setState = .{ .id = b, .state = .done } });

    try f.run(&.{ "list", "--tag", "wm" });
    try testing.expect(std.mem.find(u8, f.out.items, "kernel") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "docs") == null);

    try f.run(&.{ "list", "--state", "done" });
    try testing.expect(std.mem.find(u8, f.out.items, "docs") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "kernel") == null);

    try f.run(&.{ "list", "--word", "fix" });
    try testing.expect(std.mem.find(u8, f.out.items, "kernel") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "docs") == null);
}

test "list --not-tag: repeatable, ANDed exclusion — the autonomous-eligible bucket" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    const d = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "needs the rig", .tags = &.{"metal"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "needs a ruling", .tags = &.{"scott-decision"} } });
    try f.store.append(.{ .add = .{ .id = c, .title = "needs BOTH", .tags = &.{ "metal", "scott-decision" } } });
    try f.store.append(.{ .add = .{ .id = d, .title = "unblocked host work" } });

    // A single --not-tag drops any task carrying it.
    try f.run(&.{ "list", "--not-tag", "metal" });
    try testing.expect(std.mem.find(u8, f.out.items, "the rig") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "BOTH") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "a ruling") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "unblocked host work") != null);

    // Two --not-tags AND (both excluded independently): only the fully
    // unblocked task survives — this is the autonomous-eligible bucket.
    try f.run(&.{ "list", "--not-tag", "metal", "--not-tag", "scott-decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "the rig") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "a ruling") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "BOTH") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "unblocked host work") != null);

    // Composes with --tag (a positive filter) and bare-term search.
    try f.run(&.{ "list", "--tag", "metal", "--not-tag", "scott-decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "the rig") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "BOTH") == null);
}

test "list: multi-term AND, bare positionals, case-insensitive, tag match" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Prism windowed present polish", .tags = &.{"arc:display-prism"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "Prism TTF rasterizer", .tags = &.{} } });
    try f.store.append(.{ .add = .{ .id = c, .title = "kernel windowed input", .tags = &.{} } });

    // Two ANDed terms (one bare, one --word): only the task matching BOTH.
    try f.run(&.{ "list", "prism", "--word", "windowed" });
    try testing.expect(std.mem.find(u8, f.out.items, "polish") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "rasterizer") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "kernel windowed") == null);

    // Case-insensitive: lowercase "prism" matches "Prism".
    try f.run(&.{ "list", "prism" });
    try testing.expect(std.mem.find(u8, f.out.items, "polish") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "rasterizer") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "kernel windowed") == null);

    // Tag match: the term lives only in a tag (#arc:display-prism).
    try f.run(&.{ "list", "display-prism" });
    try testing.expect(std.mem.find(u8, f.out.items, "polish") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "rasterizer") == null);

    // An unknown --flag still errors (positionals are terms, flags are not).
    const e = f.runExpectErr(&.{ "list", "--bogus" });
    try testing.expectEqual(cli.CliError.UnknownFlag, e);
}

test "list: --limit caps output, --json emits a valid escaped array" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    // A title with a quote + backslash to exercise JSON escaping.
    try f.store.append(.{ .add = .{ .id = a, .title = "say \"hi\" \\ done", .tags = &.{"wm"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "second" } });
    try f.store.append(.{ .add = .{ .id = c, .title = "third" } });

    // --limit caps the number of lines shown.
    try f.run(&.{ "list", "--limit", "2" });
    var lines: usize = 0;
    var it = std.mem.tokenizeScalar(u8, f.out.items, '\n');
    while (it.next()) |_| lines += 1;
    try testing.expectEqual(@as(usize, 2), lines);

    // --json: escapes embedded quotes/backslashes, carries full + short id, tags.
    try f.run(&.{ "list", "--json", "wm" });
    try testing.expect(std.mem.find(u8, f.out.items, "\\\"hi\\\"") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\\\\ done") != null);
    try testing.expect(std.mem.find(u8, f.out.items, &a.text) != null); // full id
    try testing.expect(std.mem.find(u8, f.out.items, "\"tags\":[\"wm\"]") != null);
    try testing.expect(f.out.items[0] == '[');
    try testing.expect(std.mem.find(u8, f.out.items, "second") == null); // filtered out

    // Empty json result is a well-formed empty array.
    try f.run(&.{ "list", "--json", "nomatchxyz" });
    try testing.expectEqualStrings("[]\n", f.out.items);
}

test "next: positional term filters the ready frontier" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "prism windowed present" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "kernel scheduler fix" } });
    // Both are ready (no prereqs); the term narrows to the prism one.
    try f.run(&.{ "next", "prism" });
    try testing.expect(std.mem.find(u8, f.out.items, "prism windowed") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "scheduler") == null);
}

test "next --not-tag: repeatable, ANDed exclusion, composes with --arc" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "metal-blocked", .tags = &.{"metal"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "scott-blocked", .tags = &.{"scott-decision"} } });
    try f.store.append(.{ .add = .{ .id = c, .title = "clean host work" } });

    try f.run(&.{ "next", "--not-tag", "metal", "--not-tag", "scott-decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "metal-blocked") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "scott-blocked") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "clean host work") != null);
}

// ------------------- views, --as-holder, --if-done, list --decision --stale (01M5JAXKQT)

fn addT(f: *Fixture, title: []const u8, tags: []const []const u8) !Ulid {
    const id = mintId();
    try f.store.append(.{ .add = .{ .id = id, .title = title, .tags = tags } });
    return id;
}

test "next --view: config not_tags/tags select, an explicit --tag still reaches the excluded" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try addT(&f, "plain work", &.{});
    _ = try addT(&f, "metal work", &.{"metal"});
    _ = try addT(&f, "testing work", &.{"scott-testing"});
    _ = try addT(&f, "both work", &.{ "metal", "scott-testing" });

    // The sanctioned config verb accepts the array value.
    try f.run(&.{ "config", "set", "views.dispatch.not_tags", "[\"metal\",\"scott-testing\"]" });
    try f.run(&.{ "config", "set", "views.only_metal.tags", "[\"metal\"]" });

    // Excluded arm: the view hides every tagged task; included arm: bare next shows all four.
    try f.run(&.{ "next", "--view", "dispatch" });
    try testing.expect(std.mem.find(u8, f.out.items, "plain work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "metal work") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "testing work") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "both work") == null);
    try f.run(&.{ "next", "--count" });
    try testing.expectEqualStrings("4\n", f.out.items);

    // An explicit --tag reaches what the view excludes, but only for that tag:
    // a task also carrying the view's OTHER excluded tag stays out.
    try f.run(&.{ "next", "--view", "dispatch", "--tag", "metal" });
    try testing.expect(std.mem.find(u8, f.out.items, "metal work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "both work") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "plain work") == null);
    // An explicit --not-tag still applies on top of a view.
    try f.run(&.{ "next", "--view", "dispatch", "--tag", "metal", "--tag", "scott-testing", "--not-tag", "scott-testing" });
    try testing.expect(std.mem.find(u8, f.out.items, "metal work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "testing work") == null);

    // A view's `tags` selects (positive arm) and excludes the rest (negative arm).
    try f.run(&.{ "next", "--view", "only_metal" });
    try testing.expect(std.mem.find(u8, f.out.items, "metal work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "both work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "plain work") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "testing work") == null);

    // --tag without a view: keep only that tag.
    try f.run(&.{ "next", "--tag", "scott-testing" });
    try testing.expect(std.mem.find(u8, f.out.items, "testing work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "plain work") == null);
    // composes with count
    try f.run(&.{ "next", "--view", "dispatch", "--count" });
    try testing.expectEqualStrings("1\n", f.out.items);
}

test "next --view: an unknown name is an error listing the configured views" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try addT(&f, "w", &.{});
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--view", "nope" }));
    try testing.expect(std.mem.find(u8, f.out.items, "unknown view 'nope'") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "none configured") != null);
    try f.run(&.{ "config", "set", "views.zeta.not_tags", "[\"x\"]" });
    try f.run(&.{ "config", "set", "views.alpha.not_tags", "[\"y\"]" });
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--view", "nope" }));
    try testing.expect(std.mem.find(u8, f.out.items, "configured: alpha, zeta") != null);
    // The known name is not an error.
    try f.run(&.{ "next", "--view", "alpha" });
}

test "views config: a malformed entry warns and is ignored, never half-applied; good views survive" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try addT(&f, "metal work", &.{"metal"});
    var w: std.ArrayList(u8) = .empty;
    defer w.deinit(testing.allocator);

    // Clean config: no warning.
    try f.run(&.{ "config", "set", "views.good.not_tags", "[\"metal\"]" });
    try cli.appendLoadWarnings(testing.allocator, f.store, &w);
    try testing.expect(std.mem.find(u8, w.items, "views") == null);

    // A string where an array belongs, a non-string element, an unknown key, a non-object entry.
    try f.run(&.{ "config", "set", "views.bad1.not_tags", "\"metal\"" });
    try f.run(&.{ "config", "set", "views.bad2.tags", "[1]" });
    try f.run(&.{ "config", "set", "views.bad3.nottags", "[\"metal\"]" });
    try f.run(&.{ "config", "set", "views.bad4", "5" });
    try cli.appendLoadWarnings(testing.allocator, f.store, &w);
    for ([_][]const u8{ "views.bad1", "views.bad2", "views.bad3", "views.bad4" }) |n|
        try testing.expect(std.mem.find(u8, w.items, n) != null);
    try testing.expect(std.mem.find(u8, w.items, "views.good") == null);
    try testing.expectEqual(@as(usize, 1), f.store.config.views.len);
    // Ignored, so the name is unknown; the good view still applies.
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--view", "bad1" }));
    try f.run(&.{ "next", "--view", "good" });
    try testing.expect(std.mem.find(u8, f.out.items, "metal work") == null);

    // `views` itself the wrong shape.
    w.clearRetainingCapacity();
    try f.run(&.{ "config", "set", "views", "[]" });
    try cli.appendLoadWarnings(testing.allocator, f.store, &w);
    try testing.expect(std.mem.find(u8, w.items, "views is malformed") != null);
    try testing.expectEqual(@as(usize, 0), f.store.config.views.len);
}

/// An arc R with: a (open), b (leased to H), c (leased to X), d (needs a),
/// e (needs a DROPPED prereq), g (needs b), p2 (open prereq) + h (needs p2),
/// a nested arc N holding n1 (open) and n2 (leased to H), and an open decision.
const HolderArc = struct {
    r: Ulid,
    n: Ulid,
    a: Ulid,
    b: Ulid,
    c: Ulid,
    d: Ulid,
    e: Ulid,
    g: Ulid,
    h: Ulid,
    p: Ulid,
    p2: Ulid,
    n1: Ulid,
    n2: Ulid,
    dec: Ulid,
    outside: Ulid,
};

fn buildHolderArc(f: *Fixture) !HolderArc {
    var x: HolderArc = undefined;
    x.r = try addT(f, "root R", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = x.r, .declared = true } });
    x.n = try addT(f, "nested N", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = x.n, .declared = true } });
    try f.store.append(.{ .in = .{ .task = x.n, .arc = x.r, .seq = 1 } });
    x.a = try addT(f, "slice a", &.{});
    x.b = try addT(f, "slice b leased", &.{});
    x.c = try addT(f, "slice c other lease", &.{});
    x.d = try addT(f, "slice d after a", &.{});
    x.e = try addT(f, "slice e after dropped", &.{});
    x.g = try addT(f, "slice g after b", &.{});
    x.p = try addT(f, "prereq p dropped", &.{});
    x.p2 = try addT(f, "prereq p2 open", &.{});
    x.h = try addT(f, "slice h after p2", &.{});
    x.n1 = try addT(f, "nested n1", &.{});
    x.n2 = try addT(f, "nested n2 leased", &.{});
    x.dec = try addT(f, "fork dec", &.{});
    x.outside = try addT(f, "outside any arc", &.{});
    try f.store.append(.{ .decisionDeclare = .{ .id = x.dec, .declared = true } });
    for ([_]Ulid{ x.a, x.b, x.c, x.d, x.e, x.g, x.h, x.dec }, 0..) |m, i|
        try f.store.append(.{ .in = .{ .task = m, .arc = x.r, .seq = @intCast(i + 2) } });
    for ([_]Ulid{ x.n1, x.n2 }, 0..) |m, i|
        try f.store.append(.{ .in = .{ .task = m, .arc = x.n, .seq = @intCast(i + 1) } });
    try f.store.append(.{ .dep = .{ .from = x.d, .to = x.a } });
    try f.store.append(.{ .dep = .{ .from = x.e, .to = x.p } });
    try f.store.append(.{ .dep = .{ .from = x.g, .to = x.b } });
    try f.store.append(.{ .dep = .{ .from = x.h, .to = x.p2 } });
    try f.store.append(.{ .setState = .{ .id = x.p, .state = .dropped } });
    try f.store.append(.{ .setState = .{ .id = x.b, .state = .claimed, .holder = "H" } });
    try f.store.append(.{ .setState = .{ .id = x.n2, .state = .claimed, .holder = "H" } });
    try f.store.append(.{ .setState = .{ .id = x.c, .state = .claimed, .holder = "X" } });
    return x;
}

test "next --arc --as-holder: open or leased to H, nested members in, roots/decisions/blocked out" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHolderArc(&f);
    const r = &x.r.text;

    try f.run(&.{ "next", "--arc", r, "--as-holder", "H" });
    const o = f.out.items;
    // In: open slices, H's own leases, nested members (open and H-leased), and e
    // whose only prereq is DROPPED (satisfiesPrereq).
    for ([_][]const u8{ "slice a", "slice b leased", "slice e after dropped", "nested n1", "nested n2 leased", "prereq p2 open" }) |t|
        try testing.expect(std.mem.find(u8, o, t) != null);
    // Out: another holder's lease, a prereq still open/leased (even leased to H),
    // the arc's root, the nested root, the decision, a task outside the arc.
    for ([_][]const u8{ "slice c other lease", "slice d after a", "slice g after b", "slice h after p2", "root R", "nested N", "fork dec", "outside any arc", "prereq p dropped" }) |t|
        try testing.expect(std.mem.find(u8, o, t) == null);

    // The paired plain arms: without --as-holder next never shows leased work
    // and does not reach nested members; a different holder sees ITS lease only.
    try f.run(&.{ "next", "--arc", r });
    try testing.expect(std.mem.find(u8, f.out.items, "slice b leased") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "nested n2 leased") == null);
    try f.run(&.{ "next", "--arc", r, "--as-holder", "X" });
    try testing.expect(std.mem.find(u8, f.out.items, "slice c other lease") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "slice b leased") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "nested n2 leased") == null);

    // Dropped-prereq pair: an OPEN prereq blocks (h), a dropped one does not (e).
    try f.run(&.{ "next", "--arc", r, "--as-holder", "H", "--count" });
    try testing.expectEqualStrings("6\n", f.out.items);
    // composes with --count-by.
    try f.run(&.{ "next", "--arc", r, "--as-holder", "H", "--count-by", "holder" });
    try testing.expect(std.mem.find(u8, f.out.items, "H\t2\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\t4\n") != null);
    // Reads only: no lease moved.
    try testing.expectEqual(tracker.State.claimed, f.store.get(x.b).?.state);
}

test "next --as-holder: needs --arc and a non-empty holder; --if-done composes" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHolderArc(&f);
    const r = &x.r.text;
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--as-holder", "H" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--as-holder needs --arc") != null);
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--arc", r, "--as-holder", "" }));

    // With p2 hypothetically done, h is ready and p2 itself leaves the frontier.
    try f.run(&.{ "next", "--arc", r, "--as-holder", "H", "--if-done", &x.p2.text });
    try testing.expect(std.mem.find(u8, f.out.items, "slice h after p2") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "prereq p2 open") == null);
    // b is leased to H, so g stays blocked until b is (hypothetically) done too.
    try testing.expect(std.mem.find(u8, f.out.items, "slice g after b") == null);
    try f.run(&.{ "next", "--arc", r, "--as-holder", "H", "--if-done", &x.b.text });
    try testing.expect(std.mem.find(u8, f.out.items, "slice g after b") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "slice b leased") == null);
}

test "next --if-done: what closing X would unblock; unknown id errors; read-only" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try addT(&f, "task x", &.{});
    const y = try addT(&f, "task y after x", &.{});
    const z = try addT(&f, "task z after y", &.{});
    const q = try addT(&f, "task q free", &.{});
    _ = q;
    try f.store.append(.{ .dep = .{ .from = y, .to = x } });
    try f.store.append(.{ .dep = .{ .from = z, .to = y } });
    const before = try support.logLen(f.tmp.dir);

    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "task x") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "task y after x") == null);

    try f.run(&.{ "next", "--if-done", &x.text });
    try testing.expect(std.mem.find(u8, f.out.items, "task x") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "task y after x") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "task z after y") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "task q free") != null);

    // Repeatable: both closed, only z (and q) remain.
    try f.run(&.{ "next", "--if-done", &x.text, "--if-done", &y.text });
    try testing.expect(std.mem.find(u8, f.out.items, "task z after y") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "task y after x") == null);

    // composes with --count
    try f.run(&.{ "next", "--if-done", &x.text, "--count" });
    try testing.expectEqualStrings("2\n", f.out.items);
    try f.run(&.{ "next", "--count" });
    try testing.expectEqualStrings("2\n", f.out.items); // x and q
    // unknown id
    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "next", "--if-done", "ZZZZZZ" }));
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try testing.expectEqual(tracker.State.open, f.store.get(x).?.state);
}

test "next --if-done on a decision shows the work its ruling would release" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const w = try addT(&f, "gated work", &.{});
    const d = try addT(&f, "the fork", &.{});
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    try f.store.append(.{ .dep = .{ .from = w, .to = d } });
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "gated work") == null);
    try f.run(&.{ "next", "--if-done", &d.text });
    try testing.expect(std.mem.find(u8, f.out.items, "gated work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "the fork") == null);
}

test "next --arc --as-holder: a 1.3MB frontier (2200 rows) is listed whole" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const root = try addT(&f, "big root", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = root, .declared = true } });
    const n: usize = 2200;
    const pad: [600]u8 = @splat('x');
    var buf: [700]u8 = undefined;
    for (0..n) |k| {
        const title = try std.mem.print(&buf, "bulk {d:0>5} {s}", .{ k, pad });
        const id = try addT(&f, title, &.{});
        try f.store.append(.{ .in = .{ .task = id, .arc = root, .seq = @intCast(k) } });
        if (k % 2 == 0) try f.store.append(.{ .setState = .{ .id = id, .state = .claimed, .holder = "H" } });
    }
    try f.run(&.{ "next", "--arc", &root.text, "--as-holder", "H" });
    try testing.expect(f.out.items.len > 1_300_000);
    try testing.expect(std.mem.find(u8, f.out.items, "bulk 00000 ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "bulk 02199 ") != null);
    var lines: usize = 0;
    for (f.out.items) |ch| lines += @intFromBool(ch == '\n');
    try testing.expectEqual(n, lines);
    // Without the holder only the open half shows.
    try f.run(&.{ "next", "--arc", &root.text, "--count" });
    try testing.expectEqualStrings("1100\n", f.out.items);
}

test "list --decision --stale: open, no waiter, own and raisers' events all older than N days" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const old: i64 = 1000; // 1970: older than any day count
    // Decisions written at an OLD ts, straight into the fold (the append path
    // stamps wall-clock time, which is what a "new" event is).
    const Mk = struct {
        fn decision(fx: *Fixture, title: []const u8) !Ulid {
            const id = mintId();
            try fx.store.apply(.{ .add = .{ .id = id, .title = title, .ts = old } });
            try fx.store.apply(.{ .decisionDeclare = .{ .id = id, .declared = true, .ts = old } });
            return id;
        }
        fn raiser(fx: *Fixture, title: []const u8, d: Ulid) !Ulid {
            const id = mintId();
            try fx.store.apply(.{ .add = .{ .id = id, .title = title, .ts = old } });
            try fx.store.apply(.{ .raises = .{ .task = id, .decision = d, .ts = old } });
            return id;
        }
    };
    const d1 = try Mk.decision(&f, "d1 stale with old raiser");
    _ = try Mk.raiser(&f, "r1", d1);
    const d2 = try Mk.decision(&f, "d2 has a waiter");
    _ = try Mk.raiser(&f, "r2", d2);
    const w2 = mintId();
    try f.store.apply(.{ .add = .{ .id = w2, .title = "waiter", .ts = old } });
    try f.store.apply(.{ .dep = .{ .from = w2, .to = d2, .ts = old } });
    const d3 = try Mk.decision(&f, "d3 raiser touched now");
    const r3 = try Mk.raiser(&f, "r3", d3);
    try f.store.append(.{ .setPriority = .{ .id = r3, .priority = 5 } }); // stamped now
    const d4 = try Mk.decision(&f, "d4 itself touched now");
    _ = try Mk.raiser(&f, "r4", d4);
    try f.store.append(.{ .setPriority = .{ .id = d4, .priority = 5 } });
    _ = try Mk.decision(&f, "d5 stale no raiser");
    const d6 = mintId(); // born now
    try f.store.append(.{ .add = .{ .id = d6, .title = "d6 new" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = d6, .declared = true } });
    const d7 = try Mk.decision(&f, "d7 ruled long ago");
    try f.store.apply(.{ .setState = .{ .id = d7, .state = .done, .ts = old } });

    try f.run(&.{ "list", "--decision", "--stale", "1" });
    const o = f.out.items;
    try testing.expect(std.mem.find(u8, o, "d1 stale with old raiser") != null);
    try testing.expect(std.mem.find(u8, o, "d5 stale no raiser") != null);
    try testing.expect(std.mem.find(u8, o, "d2 has a waiter") == null);
    try testing.expect(std.mem.find(u8, o, "d3 raiser touched now") == null);
    try testing.expect(std.mem.find(u8, o, "d4 itself touched now") == null);
    try testing.expect(std.mem.find(u8, o, "d6 new") == null);
    try testing.expect(std.mem.find(u8, o, "d7 ruled") == null);
    try testing.expect(std.mem.find(u8, o, "waiter") == null);
    try f.run(&.{ "list", "--decision", "--stale", "1", "--count" });
    try testing.expectEqualStrings("2\n", f.out.items);

    // Without --stale the fresh and waited-on ones are all listed (the pair).
    try f.run(&.{ "list", "--decision", "--count" });
    try testing.expectEqualStrings("6\n", f.out.items);
    // A threshold older than every event leaves nothing stale.
    try f.run(&.{ "list", "--decision", "--stale", "100000", "--count" });
    try testing.expectEqualStrings("0\n", f.out.items);
    // The waiter going away makes d2 stale again.
    try f.store.apply(.{ .undep = .{ .from = w2, .to = d2, .ts = old } });
    try f.run(&.{ "list", "--decision", "--stale", "1", "--count" });
    try testing.expectEqualStrings("3\n", f.out.items);

    // --stale without --decision is a usage error.
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "list", "--stale", "1" }));
}

test "next --as-holder: nesting follows `in` only; a root reached by needs does not leak its members" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const a = try addT(&f, "arc A", &.{});
    const y = try addT(&f, "arc Y", &.{});
    const x = try addT(&f, "arc X", &.{});
    for ([_]Ulid{ a, y, x }) |r| try f.store.append(.{ .arcDeclare = .{ .id = r, .declared = true } });
    const m = try addT(&f, "member m of A", &.{});
    const y1 = try addT(&f, "y1 in Y", &.{});
    const x1 = try addT(&f, "x1 in X", &.{});
    const nested = try addT(&f, "nested root NN", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = nested, .declared = true } });
    const n1 = try addT(&f, "n1 in NN", &.{});
    try f.store.append(.{ .in = .{ .task = m, .arc = a, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = nested, .arc = a, .seq = 2 } });
    try f.store.append(.{ .in = .{ .task = n1, .arc = nested, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = y1, .arc = y, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = x1, .arc = x, .seq = 1 } });
    try f.store.append(.{ .dep = .{ .from = a, .to = y } }); // root needs root
    try f.store.append(.{ .dep = .{ .from = m, .to = x } }); // member needs an unrelated root

    try f.run(&.{ "next", "--arc", &a.text, "--as-holder", "H" });
    try testing.expect(std.mem.find(u8, f.out.items, "member m of A") == null); // m waits on X
    try testing.expect(std.mem.find(u8, f.out.items, "n1 in NN") != null); // `in` nesting still counts
    try testing.expect(std.mem.find(u8, f.out.items, "y1 in Y") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "x1 in X") == null);
    // The same arms from the other side: Y's own frontier does list y1.
    try f.run(&.{ "next", "--arc", &y.text, "--as-holder", "H" });
    try testing.expect(std.mem.find(u8, f.out.items, "y1 in Y") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "n1 in NN") == null);
}

test "next tail: --as-holder counts the holder's leased work a decision withholds; --if-done retires it" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const r = try addT(&f, "root", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = r, .declared = true } });
    const t = try addT(&f, "leased gated", &.{});
    const d = try addT(&f, "the fork", &.{});
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    try f.store.append(.{ .in = .{ .task = t, .arc = r, .seq = 1 } });
    try f.store.append(.{ .dep = .{ .from = t, .to = d } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .claimed, .holder = "H" } });

    // Holder's view: nothing listed, but the hole is named.
    try f.run(&.{ "next", "--arc", &r.text, "--as-holder", "H" });
    try testing.expect(std.mem.find(u8, f.out.items, "leased gated") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "1 task(s) withheld") != null);
    // Not the holder: its lease is nobody's frontier, so no tail.
    try f.run(&.{ "next", "--arc", &r.text, "--as-holder", "other" });
    try testing.expect(std.mem.find(u8, f.out.items, "withheld") == null);
    // The hypothetical ruling: the task shows as ready and the tail is gone.
    try f.run(&.{ "next", "--arc", &r.text, "--as-holder", "H", "--if-done", &d.text });
    try testing.expect(std.mem.find(u8, f.out.items, "leased gated") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "withheld") == null);
}

test "next --if-done equals closing them: the arc's close-out prompt surfaces, a needs on the root waits" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const r = try addT(&f, "root R", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = r, .declared = true } });
    const m1 = try addT(&f, "member one", &.{});
    const m2 = try addT(&f, "member two", &.{});
    const w = try addT(&f, "after the arc", &.{});
    try f.store.append(.{ .in = .{ .task = m1, .arc = r, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = m2, .arc = r, .seq = 2 } });
    try f.store.append(.{ .dep = .{ .from = w, .to = r } });
    try f.store.append(.{ .setState = .{ .id = m1, .state = .done } });

    // Undrained: no close-out prompt.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "root R") == null);
    // m2 hypothetically closed: the root surfaces; w still waits on the root's STATE.
    try f.run(&.{ "next", "--if-done", &m2.text });
    try testing.expect(std.mem.find(u8, f.out.items, "root R") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "after the arc") == null);
    // The root listed too: w is released and the root itself leaves.
    try f.run(&.{ "next", "--if-done", &m2.text, "--if-done", &r.text });
    try testing.expect(std.mem.find(u8, f.out.items, "root R") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "after the arc") != null);
    // Same answer as really closing m2.
    try f.run(&.{ "next", "--if-done", &m2.text });
    const hypothetical = try testing.allocator.dupe(u8, f.out.items);
    defer testing.allocator.free(hypothetical);
    try f.store.append(.{ .setState = .{ .id = m2, .state = .done } });
    try f.run(&.{"next"});
    try testing.expectEqualStrings(hypothetical, f.out.items);
}

test "next tail: --if-done leaves its own ids out of the withheld note, in every output mode" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try addT(&f, "gated x", &.{});
    const d = try addT(&f, "the fork", &.{});
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    try f.store.append(.{ .dep = .{ .from = x, .to = d } });

    // Baseline: x is withheld, in the tail and in both stderr notes.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "1 task(s) withheld") != null);
    try f.run(&.{ "next", "--count" });
    try testing.expect(std.mem.find(u8, f.warn.items, "1 task(s) withheld") != null);
    try f.run(&.{ "next", "--count-by", "state" });
    try testing.expect(std.mem.find(u8, f.warn.items, "1 task(s) withheld") != null);

    // Hypothetically closed, x is not withheld by anything.
    try f.run(&.{ "next", "--if-done", &x.text });
    try testing.expect(std.mem.find(u8, f.out.items, "withheld") == null);
    try f.run(&.{ "next", "--if-done", &x.text, "--count" });
    try testing.expect(std.mem.find(u8, f.warn.items, "withheld") == null);
    try f.run(&.{ "next", "--if-done", &x.text, "--count-by", "state" });
    try testing.expect(std.mem.find(u8, f.warn.items, "withheld") == null);
}

test "next tail: an arc root that --if-done drains is counted as withheld by its decision" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const r = try addT(&f, "root R", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = r, .declared = true } });
    const m = try addT(&f, "last member", &.{});
    const d = try addT(&f, "the fork", &.{});
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    try f.store.append(.{ .in = .{ .task = m, .arc = r, .seq = 1 } });
    try f.store.append(.{ .dep = .{ .from = r, .to = d } });

    // Undrained root: not a candidate, no tail.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "last member") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "withheld") == null);
    // Drained by the hypothetical: the close-out is ready but for the fork.
    try f.run(&.{ "next", "--if-done", &m.text });
    try testing.expect(std.mem.find(u8, f.out.items, "root R") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "1 task(s) withheld") != null);
}

test "--view on a malformed view says malformed, not unknown" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try addT(&f, "w", &.{});
    try f.run(&.{ "config", "set", "views.bad.not_tags", "\"metal\"" });
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--view", "bad" }));
    try testing.expect(std.mem.find(u8, f.out.items, "malformed") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "unknown view") == null);
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "next", "--view", "other" }));
    try testing.expect(std.mem.find(u8, f.out.items, "unknown view") != null);
}

test "list --decision --stale: a dropped waiter is nobody waiting, before and after compact" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const old: i64 = 1000;
    const d1 = mintId(); // waiter dropped -> still stale
    const w1 = mintId();
    const d2 = mintId(); // waiter open -> never stale
    const w2 = mintId();
    try support.writeRawFile(f.tmp.dir, "log.jsonl", &.{
        .{ .add = .{ .id = d1, .title = "d1 dropped waiter", .ts = old } },
        .{ .decisionDeclare = .{ .id = d1, .declared = true, .ts = old } },
        .{ .add = .{ .id = w1, .title = "w1", .ts = old } },
        .{ .dep = .{ .from = w1, .to = d1, .ts = old } },
        .{ .setState = .{ .id = w1, .state = .dropped, .ts = old } },
        .{ .add = .{ .id = d2, .title = "d2 open waiter", .ts = old } },
        .{ .decisionDeclare = .{ .id = d2, .declared = true, .ts = old } },
        .{ .add = .{ .id = w2, .title = "w2", .ts = old } },
        .{ .dep = .{ .from = w2, .to = d2, .ts = old } },
    });
    try f.reopen();
    try f.run(&.{ "list", "--decision", "--stale", "1" });
    try testing.expect(std.mem.find(u8, f.out.items, "d1 dropped waiter") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "d2 open waiter") == null);
    try f.run(&.{"compact"});
    try f.reopen();
    try f.run(&.{ "list", "--decision", "--stale", "1" });
    try testing.expect(std.mem.find(u8, f.out.items, "d1 dropped waiter") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "d2 open waiter") == null);
}

// ----------------------------------------------------------- compact CLI

test "trk compact: prints summary line, rejects extra args" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    // Add a couple tasks.
    try f.run(&.{ "add", "Task one" });
    try f.run(&.{ "add", "Task two" });

    // Compact: should print the summary line.
    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.out.items, "compacted:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "live tasks") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "log truncated") != null);

    // A stray token is an error. UnknownFlag, not UsageError: `compact` now
    // takes a flag (--dry-run), which puts it under the same convention as
    // cmdArc/cmdIn/migrate-shorts — a token the flag loop cannot place.
    const e = f.runExpectErr(&.{ "compact", "extra" });
    try testing.expectEqual(error.UnknownFlag, e);
}

test "trk compact: a sabotaged write is REFUSED, names the diverged id on stdout, and restores the files" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const keep_id = mintId();
    const hit_id = mintId();
    try f.store.append(.{ .add = .{ .id = keep_id, .title = "Keep", .body = "keep's real body" } });
    try f.store.append(.{ .add = .{ .id = hit_id, .title = "Hit", .body = "hit's real body" } });

    try f.run(&.{"compact"}); // baseline compact: both survive, files established

    // Sabotage the NEXT compact's write for "Hit" only.
    f.store.test_sabotage_body = .{ .id = hit_id, .replacement = "CORRUPTED" };

    const e = f.runExpectErr(&.{"compact"});
    try testing.expectEqual(error.CompactVerifyFailed, e);

    // The CLI's own message (stdout) names the diverged id and says the
    // files were restored — not just a bare error name.
    try testing.expect(std.mem.find(u8, f.out.items, "REFUSED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "RESTORED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, &hit_id.text) != null);

    // The real on-disk state (reloaded fresh) still shows Hit's TRUE body.
    var check = Store.open(testing.allocator, io, f.tmp.dir);
    defer check.deinit();
    try check.load();
    try testing.expectEqualStrings("hit's real body", check.get(hit_id).?.body);
}

// ----------------------------------------------------------- doc subcommand (Wave 4)

test "trk doc set/list/resolve: basic registry operations" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // doc list on empty store.
    try f.run(&.{ "doc", "list" });
    try testing.expect(std.mem.find(u8, f.out.items, "no doc paths") != null);

    // Register a path.
    try f.run(&.{ "doc", "set", "issue-tracker", "docs/design/issue-tracker.md" });
    try testing.expect(std.mem.find(u8, f.out.items, "issue-tracker") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "docs/design/issue-tracker.md") != null);

    // doc list now shows the entry.
    try f.run(&.{ "doc", "list" });
    try testing.expect(std.mem.find(u8, f.out.items, "issue-tracker") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "->") != null);

    // doc resolve returns the path.
    try f.run(&.{ "doc", "resolve", "issue-tracker" });
    try testing.expect(std.mem.find(u8, f.out.items, "docs/design/issue-tracker.md") != null);

    // doc resolve of unknown id -> NoSuchId error with clean message.
    const e = f.runExpectErr(&.{ "doc", "resolve", "no-such-doc" });
    try testing.expectEqual(error.NoSuchId, e);
    try testing.expect(std.mem.find(u8, f.out.items, "not registered") != null);

    // Usage errors.
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "doc", "set" }));
    // An empty path would silently unregister (that is `doc unset`); a `#` in an id is uncitable.
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "doc", "set", "issue-tracker", "" }));
    try testing.expect(std.mem.find(u8, f.out.items, "doc unset") != null);
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "doc", "set", "a#b", "x.md" }));
    try f.run(&.{ "doc", "resolve", "issue-tracker" });
    try testing.expect(std.mem.find(u8, f.out.items, "docs/design/issue-tracker.md") != null);
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "doc", "list", "extra" }));
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "doc", "resolve" }));
    try testing.expectEqual(error.UnknownCommand, f.runExpectErr(&.{ "doc", "frobnicate" }));
}

test "trk doc: render shows resolved path#section for registered docref, raw id for unregistered" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const task = mintId();
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc" } });
    try f.store.append(.{ .add = .{ .id = task, .title = "My task" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = task, .arc = arc, .seq = 0 } });

    // Two docrefs: one registered, one not.
    try f.store.append(.{ .docref = .{ .id = task, .doc_id = "registered-doc", .section_id = "design" } });
    try f.store.append(.{ .docref = .{ .id = task, .doc_id = "unknown-doc", .section_id = "impl" } });

    // Register only the first.
    try f.store.append(.{ .setDocPath = .{ .doc_id = "registered-doc", .path = "docs/design/registered.md" } });

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try f.c.renderMarkdown(&buf, false);

    // Registered: rendered as path#section.
    try testing.expect(std.mem.find(u8, buf.items, "docs/design/registered.md#design") != null);
    // Unregistered: rendered as raw doc_id#section (falls back, no crash).
    try testing.expect(std.mem.find(u8, buf.items, "unknown-doc#impl") != null);
    // The raw "registered-doc" string must NOT appear (it was resolved to the path).
    try testing.expect(std.mem.find(u8, buf.items, "(registered-doc#") == null);
}

test "trk doc list output is sorted by doc_id" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Register in reverse alphabetical order.
    try f.run(&.{ "doc", "set", "zebra", "docs/z.md" });
    try f.run(&.{ "doc", "set", "alpha", "docs/a.md" });
    try f.run(&.{ "doc", "set", "mango", "docs/m.md" });

    try f.run(&.{ "doc", "list" });
    const out = f.out.items;

    // "alpha" must precede "mango" which must precede "zebra" in the output.
    const pos_alpha = std.mem.find(u8, out, "alpha").?;
    const pos_mango = std.mem.find(u8, out, "mango").?;
    const pos_zebra = std.mem.find(u8, out, "zebra").?;
    try testing.expect(pos_alpha < pos_mango);
    try testing.expect(pos_mango < pos_zebra);
}

// ----------------------------------------------------------- show (Wave 5)

test "trk show: full detail with prereqs, dependents, arc, docrefs" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const pre = mintId();
    const task = mintId();
    const dep = mintId();

    try f.store.append(.{ .add = .{ .id = arc, .title = "My Arc" } });
    try f.store.append(.{ .add = .{ .id = pre, .title = "Prereq task" } });
    try f.store.append(.{ .add = .{ .id = task, .title = "The Task", .body = "body text", .tags = &.{"wm"} } });
    try f.store.append(.{ .add = .{ .id = dep, .title = "Dep task" } });
    try f.store.append(.{ .setState = .{ .id = pre, .state = .done } });
    try f.store.append(.{ .dep = .{ .from = task, .to = pre } }); // task needs pre
    try f.store.append(.{ .dep = .{ .from = dep, .to = task } }); // dep needs task
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = task, .arc = arc, .seq = 2 } });
    try f.store.append(.{ .docref = .{ .id = task, .doc_id = "myref", .section_id = "s1" } });
    try f.store.append(.{ .setDocPath = .{ .doc_id = "myref", .path = "docs/myref.md" } });

    try f.run(&.{ "show", &task.text });
    const out = f.out.items;

    // Core fields
    try testing.expect(std.mem.find(u8, out, "id:") != null);
    try testing.expect(std.mem.find(u8, out, "The Task") != null);
    try testing.expect(std.mem.find(u8, out, "body text") != null);
    try testing.expect(std.mem.find(u8, out, "#wm") != null);

    // Prereqs section
    try testing.expect(std.mem.find(u8, out, "prereqs (needs):") != null);
    try testing.expect(std.mem.find(u8, out, "Prereq task") != null);

    // Dependents section
    try testing.expect(std.mem.find(u8, out, "dependents (needs this):") != null);
    try testing.expect(std.mem.find(u8, out, "Dep task") != null);

    // Arcs section
    try testing.expect(std.mem.find(u8, out, "arcs:") != null);
    try testing.expect(std.mem.find(u8, out, "My Arc") != null);
    try testing.expect(std.mem.find(u8, out, "seq=2") != null);

    // Doc-refs section: resolved path#section
    try testing.expect(std.mem.find(u8, out, "doc-refs:") != null);
    try testing.expect(std.mem.find(u8, out, "docs/myref.md#s1") != null);
}

test "trk show: unknown id errors cleanly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const e = f.runExpectErr(&.{ "show", "ZZZZZZ" });
    try testing.expectEqual(cli.CliError.NoSuchId, e);
}

test "trk next: unset priority prints `unset`, and an explicit one leads the frontier" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const member = mintId(); // arc'd, priority unset
    const urgent = mintId(); // arcless, priority -5

    try f.store.append(.{ .add = .{ .id = arc, .title = "The Arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = member, .title = "Arc member" } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .add = .{ .id = urgent, .title = "Urgent standalone" } });
    try f.store.append(.{ .setPriority = .{ .id = urgent, .priority = -5 } });

    try f.run(&.{"next"});
    const out = f.out.items;

    // Both columns print `-` when unset; a set priority prints its number.
    try testing.expect(std.mem.find(u8, out, "[0/unset]  Arc member") != null);
    try testing.expect(std.mem.find(u8, out, "[-/-5]  Urgent standalone") != null);

    // The arcless, deliberately-raised task leads the arc'd default one.
    const iu = std.mem.find(u8, out, "Urgent standalone").?;
    const im = std.mem.find(u8, out, "Arc member").?;
    try testing.expect(iu < im);

    // `show` spells the sentinel out rather than printing a bare 0.
    try f.run(&.{ "show", &member.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: unset (ranks 100)") != null);
    try f.run(&.{ "show", &urgent.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: -5") != null);
}

test "trk compact: a ghost is GC'd and reported by id, not refused" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const live = mintId();
    const ghost = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "real task" } });
    // An event for an id with no `add` — what a union-merged log looks like
    // after a compact GC'd the original (01M0EJGYH).
    try f.store.append(.{ .setBody = .{ .id = ghost, .body = "orphaned body" } });

    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.out.items, "compacted:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "ghost id(s) GC'd") != null);
    // The report must NAME the id: it is the only handle a recovery has.
    try testing.expect(std.mem.find(u8, f.out.items, &ghost.text) != null);
    try testing.expect(std.mem.find(u8, f.out.items, "quarantine.jsonl") != null);

    // `--force` is gone with the refusal it existed to bypass.
    const e = f.runExpectErr(&.{ "compact", "--force" });
    try testing.expectEqual(@as(anyerror, error.UnknownFlag), e);
    // And it is refused as an unknown flag, not quietly near-matched onto the
    // one flag compact does take — those two mean opposite things.
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean") == null);
}

test "trk edit --replace-body -: reads stdin, round-trips byte-stable, never stores a literal dash" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "t", .body = "old body" } });

    // Wire a file as stdin — the same read path main.zig gives the real one.
    try f.tmp.dir.writeFile(io, .{
        .sub_path = "stdin.txt",
        // Trailing newline is what `trk show <id> --body` emits.
        .data = "para one\n\npara two with \"quotes\" and $dollars\n",
    });
    const in = try f.tmp.dir.openFile(io, "stdin.txt", .{});
    defer in.close(io);
    f.c.stdin = in;

    try f.run(&.{ "edit", &task.text, "--replace-body", "-" });

    // Exactly one trailing newline trimmed — the one `show --body` added — so
    // the body is what was piped, not a literal "-" (the old silent behavior).
    try testing.expectEqualStrings(
        "para one\n\npara two with \"quotes\" and $dollars",
        f.store.get(task).?.body,
    );

    // And `show --body` re-adds exactly that newline, so the pipe round-trips.
    try f.run(&.{ "show", &task.text, "--body" });
    try testing.expectEqualStrings(
        "para one\n\npara two with \"quotes\" and $dollars\n",
        f.out.items,
    );
}

test "trk edit --replace-body -: refuses an empty stdin and an unwired one, leaving the body intact" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "t", .body = "precious body" } });

    // No stdin wired at all: refuse rather than store "-".
    {
        const e = f.runExpectErr(&.{ "edit", &task.text, "--replace-body", "-" });
        try testing.expectEqual(@as(anyerror, error.UsageError), e);
        try testing.expect(std.mem.find(u8, f.out.items, "no stdin to read") != null);
        try testing.expectEqualStrings("precious body", f.store.get(task).?.body);
    }

    // Wired but empty — a pipe whose upstream produced nothing. Blanking the
    // body here is the same data loss under a different name.
    {
        try f.tmp.dir.writeFile(io, .{ .sub_path = "empty.txt", .data = "" });
        const in = try f.tmp.dir.openFile(io, "empty.txt", .{});
        defer in.close(io);
        f.c.stdin = in;

        const e = f.runExpectErr(&.{ "edit", &task.text, "--replace-body", "-" });
        try testing.expectEqual(@as(anyerror, error.UsageError), e);
        try testing.expect(std.mem.find(u8, f.out.items, "stdin was empty") != null);
        try testing.expectEqualStrings("precious body", f.store.get(task).?.body);
    }

    // `--replace-body ""` remains the explicit way to clear it.
    try f.run(&.{ "edit", &task.text, "--replace-body", "" });
    try testing.expectEqualStrings("", f.store.get(task).?.body);
}

test "trk add --body -: the same stdin path on the create half" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.tmp.dir.writeFile(io, .{ .sub_path = "stdin.txt", .data = "piped body\n" });
    const in = try f.tmp.dir.openFile(io, "stdin.txt", .{});
    defer in.close(io);
    f.c.stdin = in;

    try f.run(&.{ "add", "piped", "--arc", "--body", "-" });
    const id = try tracker.ulid.parse(std.mem.trim(u8, f.out.items, " \n"));
    try testing.expectEqualStrings("piped body", f.store.get(id).?.body);
}

test "add and decision refuse a repeated --body (no leaked stdin buffer), a blank title, and --seq without --in" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.tmp.dir.writeFile(io, .{ .sub_path = "stdin.txt", .data = "piped body\n" });
    const before = f.store.count();

    // The testing allocator turns a leaked first stdin buffer into a failure.
    for ([_][]const u8{ "add", "decision" }) |verb| {
        const in = try f.tmp.dir.openFile(io, "stdin.txt", .{}); // fresh offset per verb
        defer in.close(io);
        f.c.stdin = in;
        try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ verb, "T", "--body", "-", "--body", "x" }));
        try testing.expect(std.mem.find(u8, f.out.items, "--body given twice") != null);
        for ([_][]const u8{ "", "   ", "\t\n" }) |blank| {
            try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ verb, blank }));
        }
        try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ verb, "T", "--seq", "3" }));
        try testing.expect(std.mem.find(u8, f.out.items, "needs --in") != null);
        // A line break would end the rendered bullet/heading early.
        for ([_][]const u8{ "a\nb", "a\rb" }) |broken| {
            try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ verb, broken }));
            try testing.expect(std.mem.find(u8, f.out.items, "may not contain a newline") != null);
            try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ verb, "T", "--tag", broken }));
            try testing.expect(std.mem.find(u8, f.out.items, "may not contain a newline") != null);
        }
    }
    try testing.expectEqual(before, f.store.count());

    // `edit --title` / `--add-tag` refuse the same, leaving the task untouched.
    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "keep" } });
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "edit", &task.text, "--title", "x\ny" }));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "edit", &task.text, "--add-tag", "x\ny" }));
    try testing.expectEqualStrings("keep", f.store.get(task).?.title);
    try testing.expectEqual(@as(usize, 0), f.store.get(task).?.tags.items.len);
}

test "a stdin body pre-read that nothing consumed is freed on an early usage error (01M9403ZD)" {
    // The write-session pre-read owns its buffer until a body flag takes it; a
    // dash-leading title (unknown flag) errors before that, and the buffer was
    // only cleared, never freed. std.testing.allocator fails the test on a leak.
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "t", .body = "old" } });

    try f.tmp.dir.writeFile(io, .{ .sub_path = "stdin.txt", .data = "piped body\n" });
    const cases = [_][]const []const u8{
        &.{ "add", "--pad T@TEXT anchor", "--body", "-" },
        &.{ "edit", "--bogus", "--replace-body", "-" },
        &.{ "edit", "--bogus", "--append-body", "-" },
    };
    for (cases) |args| {
        const in = try f.tmp.dir.openFile(io, "stdin.txt", .{});
        defer in.close(io);
        f.c.stdin = in;
        try testing.expectEqual(@as(anyerror, error.UnknownFlag), f.runExpectErr(args));
    }
    try testing.expectEqualStrings("old", f.store.get(task).?.body);
}

// ----------------------------------------------------------- edit (Wave 5)

test "trk edit: title/body/add-tag/priority all apply; rm-tag removes" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "old title", .body = "old body", .tags = &.{"foo"} } });

    // Edit: change title, body, add tag, set priority.
    try f.run(&.{ "edit", &task.text, "--title", "new title", "--replace-body", "new body", "--add-tag", "bar", "--priority", "5" });

    const t = f.store.get(task).?;
    try testing.expectEqualStrings("new title", t.title);
    try testing.expectEqualStrings("new body", t.body);
    try testing.expectEqual(@as(i32, 5), t.priority);

    // Both tags present: foo (from add) and bar (from --add-tag).
    var found_foo = false;
    var found_bar = false;
    for (t.tags.items) |tg| {
        if (std.mem.eql(u8, tg, "foo")) found_foo = true;
        if (std.mem.eql(u8, tg, "bar")) found_bar = true;
    }
    try testing.expect(found_foo);
    try testing.expect(found_bar);

    // Now remove "foo".
    try f.run(&.{ "edit", &task.text, "--rm-tag", "foo" });
    const t2 = f.store.get(task).?;
    var has_foo = false;
    for (t2.tags.items) |tg| if (std.mem.eql(u8, tg, "foo")) {
        has_foo = true;
    };
    try testing.expect(!has_foo);

    // Removing a tag the task does not carry is an idempotent no-op: it succeeds and
    // leaves the tag set alone.
    const before_tags = f.store.get(task).?.tags.items.len;
    try f.run(&.{ "edit", &task.text, "--rm-tag", "never-had-this" });
    try testing.expectEqual(before_tags, f.store.get(task).?.tags.items.len);
    try testing.expectEqualStrings("new title", f.store.get(task).?.title);
}

// --------------------------------------------- init + config (plugin-packaging)

test "trk init scaffolds .tracker/, config.json, and a starter TODO.md" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{"init"});

    // All three artifacts exist under the tmp dir.
    try f.tmp.dir.access(io, ".tracker/log.jsonl", .{});
    try f.tmp.dir.access(io, ".tracker/config.json", .{});
    try f.tmp.dir.access(io, "docs/TODO.md", .{});

    // config.json carries the default render.out.
    const cfg = try f.tmp.dir.readFileAlloc(io, ".tracker/config.json", alloc, .unlimited);
    defer alloc.free(cfg);
    try testing.expect(std.mem.find(u8, cfg, "\"out\": \"docs/TODO.md\"") != null);

    // The seeded TODO.md is a valid projection (carries the generated header).
    const todo = try f.tmp.dir.readFileAlloc(io, "docs/TODO.md", alloc, .unlimited);
    defer alloc.free(todo);
    try testing.expect(std.mem.find(u8, todo, "TODO — remaining work") != null);
}

test "trk init --out with a backslash and a quote seeds a config.json that still parses, --force included" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    // A quote is not a legal Windows filename character (init creates the
    // file, BadPathName); the backslash is still escaped there, as a separator.
    const path = if (builtin.os.tag == .windows) "docs\\my x.md" else "docs\\my \"x\".md";

    for ([_][]const []const u8{ &.{ "init", "--out", path }, &.{ "init", "--force", "--out", path } }) |args| {
        try f.run(args);
        const cfg = try f.tmp.dir.readFileAlloc(io, ".tracker/config.json", alloc, .unlimited);
        defer alloc.free(cfg);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, cfg, .{});
        defer parsed.deinit();
        const out = parsed.value.object.get("render").?.object.get("out").?.string;
        try testing.expectEqualStrings(path, out);
    }
}

test "trk init is idempotent and never clobbers an existing TODO.md" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{"init"});
    // Hand-edit the projection out from under the tracker.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "docs/TODO.md", .data = "HAND EDIT\n", .flags = .{} });

    // Second init: reports the artifacts exist, leaves the file byte-for-byte intact.
    try f.run(&.{"init"});
    try testing.expect(std.mem.find(u8, f.out.items, "already exists") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "never overwrites") != null);

    const todo = try f.tmp.dir.readFileAlloc(io, "docs/TODO.md", alloc, .unlimited);
    defer alloc.free(todo);
    try testing.expectEqualStrings("HAND EDIT\n", todo);
}

test "trk init writes .tracker/.gitattributes with all three pins; --no-gitattributes skips it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{"init"});
    const ga = try f.tmp.dir.readFileAlloc(io, ".tracker/.gitattributes", alloc, .unlimited);
    defer alloc.free(ga);

    // The log union-merges (parallel-worktree appends combine); the two
    // whole-file baselines are pinned to the default text driver so a raced
    // compact SURFACES as a conflict instead of being silently combined.
    try testing.expect(std.mem.find(u8, ga, "\nlog.jsonl merge=union\n") != null);
    try testing.expect(std.mem.find(u8, ga, "\nsnapshot.jsonl merge=text\n") != null);
    try testing.expect(std.mem.find(u8, ga, "\nquarantine.jsonl merge=text\n") != null);
    // Patterns are RELATIVE to .tracker/ — a repo-root-anchored path here would
    // silently match nothing, since the file lives inside the directory.
    try testing.expect(std.mem.find(u8, ga, "/.tracker/") == null);

    // Opt out: no file at all, and init still succeeds.
    var f2 = try Fixture.init(alloc);
    defer f2.deinit();
    try f2.run(&.{ "init", "--no-gitattributes" });
    try testing.expectError(error.FileNotFound, f2.tmp.dir.access(io, ".tracker/.gitattributes", .{}));
    try f2.tmp.dir.access(io, ".tracker/log.jsonl", .{});
}

test "trk init never clobbers a tuned .gitattributes" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{"init"});

    // A project may have tuned it (an extra pin, a house comment). Same ruling
    // as TODO.md: init creates, it never overwrites.
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitattributes",
        .data = "log.jsonl merge=union\n# house rule\n",
        .flags = .{},
    });
    try f.run(&.{"init"});
    const ga = try f.tmp.dir.readFileAlloc(io, ".tracker/.gitattributes", alloc, .unlimited);
    defer alloc.free(ga);
    try testing.expectEqualStrings("log.jsonl merge=union\n# house rule\n", ga);
    try testing.expect(std.mem.find(u8, f.out.items, ".gitattributes already exists") != null);
}

test "trk init writes .tracker/.gitignore covering backup/; --no-gitignore skips it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{"init"});
    const gi = try f.tmp.dir.readFileAlloc(io, ".tracker/.gitignore", alloc, .unlimited);
    defer alloc.free(gi);

    // compact's pre-rewrite backup runs are what makes an ignore rule
    // necessary in the first place — assert the line is actually present,
    // not merely that the file exists.
    try testing.expect(std.mem.find(u8, gi, "\nbackup/\n") != null);
    // log.jsonl/snapshot.jsonl/config.json/quarantine.jsonl are meant to be
    // committed — none of them may appear as an ignored pattern.
    try testing.expect(std.mem.find(u8, gi, "log.jsonl\n") == null);
    try testing.expect(std.mem.find(u8, gi, "snapshot.jsonl\n") == null);
    try testing.expect(std.mem.find(u8, gi, "quarantine.jsonl\n") == null);

    // Opt out: no file at all, and init still succeeds.
    var f2 = try Fixture.init(alloc);
    defer f2.deinit();
    try f2.run(&.{ "init", "--no-gitignore" });
    try testing.expectError(error.FileNotFound, f2.tmp.dir.access(io, ".tracker/.gitignore", .{}));
    try f2.tmp.dir.access(io, ".tracker/log.jsonl", .{});
}

test "trk init never clobbers a tuned .gitignore" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{"init"});

    // Same non-destructive contract as .gitattributes/TODO.md: init creates,
    // it never overwrites.
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitignore",
        .data = "backup/\n# house rule\n",
        .flags = .{},
    });
    try f.run(&.{"init"});
    const gi = try f.tmp.dir.readFileAlloc(io, ".tracker/.gitignore", alloc, .unlimited);
    defer alloc.free(gi);
    try testing.expectEqualStrings("backup/\n# house rule\n", gi);
    try testing.expect(std.mem.find(u8, f.out.items, ".gitignore already exists") != null);
}

test "re-running trk init in an existing repo backfills a missing .gitignore without touching .gitattributes" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Simulate a repo that ran an OLDER `trk init` (before .gitignore
    // existed): write everything init writes except .tracker/.gitignore.
    try f.run(&.{"init"});
    try f.tmp.dir.deleteFile(io, ".tracker/.gitignore");
    const ga_before = try f.tmp.dir.readFileAlloc(io, ".tracker/.gitattributes", alloc, .unlimited);
    defer alloc.free(ga_before);

    // Re-running init is the migration: it backfills the missing file and
    // leaves every other artifact byte-for-byte alone.
    try f.run(&.{"init"});
    try f.tmp.dir.access(io, ".tracker/.gitignore", .{});
    const ga_after = try f.tmp.dir.readFileAlloc(io, ".tracker/.gitattributes", alloc, .unlimited);
    defer alloc.free(ga_after);
    try testing.expectEqualStrings(ga_before, ga_after);
}

test "trk compact warns (on stderr) when the .gitattributes pins are missing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "a task" } });

    // No .tracker/.gitattributes at all (the Fixture scaffolds the store
    // directly, without going through `init`).
    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.warn.items, ".gitattributes is absent") != null);
    // The warning is stderr-bound: stdout stays scriptable.
    try testing.expect(std.mem.find(u8, f.out.items, ".gitattributes") == null);

    // A file that exists but has lost a pin names the missing line specifically.
    f.warn.clearRetainingCapacity();
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitattributes",
        .data = "log.jsonl merge=union\nsnapshot.jsonl merge=text\n",
        .flags = .{},
    });
    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.warn.items, "quarantine.jsonl merge=text") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "log.jsonl merge=union") == null);

    // All three present -> silent.
    f.warn.clearRetainingCapacity();
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitattributes",
        .data = tracker.store.gitattributes_text,
        .flags = .{},
    });
    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.warn.items, ".gitattributes") == null);
}

test "compact's pin check matches whole lines, not comment mentions" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // One append so `.tracker/` exists on disk (the Fixture creates it lazily).
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "a task" } });

    // The shipped file NAMES every pattern in its comments. A substring check
    // would pass on a file that only talks about the pins without setting them.
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitattributes",
        .data = "# we should add log.jsonl merge=union and snapshot.jsonl merge=text someday\n",
        .flags = .{},
    });
    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.warn.items, "log.jsonl merge=union") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "snapshot.jsonl merge=text") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "quarantine.jsonl merge=text") != null);
}

test "compact warns for tombstones.jsonl specifically on a PRE-EXISTING store's legacy 3-pin .gitattributes (01M2N0QW2)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "a task" } });

    // The exact byte-for-byte content `trk init` wrote BEFORE the tombstones
    // pin was added to the template (eb427ca) — what every store created
    // before that commit still carries today, verbatim (confirmed against
    // both this repo's own .tracker/.gitattributes and Enix's). `init` never
    // rewrites an existing .gitattributes, so this file can never self-heal;
    // `compact`'s check is what has to catch it.
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitattributes",
        .data =
        \\# Written by `trk init`. Kept INSIDE .tracker/ deliberately: git resolves
        \\# attributes per directory and the file nearest the path wins, so these
        \\# cannot be overridden by a broader pattern in a parent .gitattributes.
        \\#
        \\# The append-only event log: every line is an independent, idempotent event.
        \\# Union-merge so parallel-worktree appends combine instead of conflicting —
        \\# that is what lets a lane close its OWN tasks in its worktree and have the
        \\# events merge on integration. Merge-SAFE, not a general CRDT: it rests on
        \\# the fan-out invariant that each writer mutates only its own disjoint tasks.
        \\log.jsonl merge=union
        \\#
        \\# Whole-file baselines, written ONLY by a serialized, orchestrator-only
        \\# `compact` (read-modify-rename, not append). Two sides diverging here means
        \\# two compactions raced — a rule violation that must SURFACE as a conflict,
        \\# never be silently combined. snapshot.jsonl is replayed on every load, so a
        \\# union merge would interleave two baselines and duplicate/revert state;
        \\# quarantine.jsonl (the ghost-retirement spool) is never read back by trk, so
        \\# unioning it is merely wrong rather than corrupting — pinned for the same
        \\# reason and to keep the pair symmetric.
        \\snapshot.jsonl merge=text
        \\quarantine.jsonl merge=text
        \\
        ,
        .flags = .{},
    });
    try f.run(&.{"compact"});
    // POSITIVE: the one pin this legacy file lacks is named.
    try testing.expect(std.mem.find(u8, f.warn.items, "tombstones.jsonl merge=union") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "tombstone-bodies.jsonl merge=union") != null);
    // NEGATIVE: the three pins the legacy file already carries are NOT
    // re-flagged — a check that warned on everything regardless of content
    // would pass this same assertion for the wrong reason.
    try testing.expect(std.mem.find(u8, f.warn.items, "log.jsonl merge=union` line") == null);
    try testing.expect(std.mem.find(u8, f.warn.items, "snapshot.jsonl merge=text` line") == null);
    try testing.expect(std.mem.find(u8, f.warn.items, "quarantine.jsonl merge=text` line") == null);
}

test "trk init --force rewrites config with a custom --out; leaves an existing TODO.md" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{"init"});
    try f.tmp.dir.writeFile(io, .{ .sub_path = "docs/TODO.md", .data = "KEEP\n", .flags = .{} });

    try f.run(&.{ "init", "--force", "--out", "custom/PLAN.md" });
    const cfg = try f.tmp.dir.readFileAlloc(io, ".tracker/config.json", alloc, .unlimited);
    defer alloc.free(cfg);
    try testing.expect(std.mem.find(u8, cfg, "custom/PLAN.md") != null);

    // The pre-existing default TODO.md is untouched (force rewrites config only).
    const todo = try f.tmp.dir.readFileAlloc(io, "docs/TODO.md", alloc, .unlimited);
    defer alloc.free(todo);
    try testing.expectEqualStrings("KEEP\n", todo);
}

test "trk render honors config render.out with no --out; --out overrides" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "ready task" } });

    // Config points render at a nested path; render with no --out writes there
    // (and mkdir -p's the parent).
    f.store.config.render_out = "out/A.md";
    try f.run(&.{"render"});
    const a = try f.tmp.dir.readFileAlloc(io, "out/A.md", alloc, .unlimited);
    defer alloc.free(a);
    try testing.expect(std.mem.find(u8, a, "ready task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "wrote ") != null);

    // Explicit --out beats config.
    try f.run(&.{ "render", "--out", "B.md" });
    try f.tmp.dir.access(io, "B.md", .{});
}

test "trk render with no config and no --out goes to stdout" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{"render"});
    // The projection landed in the out buffer (stdout), not written to a file.
    try testing.expect(std.mem.find(u8, f.out.items, "TODO — remaining work") != null);
}

test "trk archive APPENDS to config archive.out under a dated heading; dry-run never touches the file" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = mintId();
    const u = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "done item" } });
    try f.store.append(.{ .add = .{ .id = u, .title = "later item" } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .done } });

    // Pre-existing content (a changelog header) must survive every run.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "CHANGELOG.md", .data = "# Changelog\n", .flags = .{} });
    f.store.config.archive_out = "CHANGELOG.md";

    // dry-run: bullets preview on stdout, file untouched, nothing flipped.
    try f.run(&.{ "archive", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "- done item") != null);
    try testing.expectEqual(tracker.State.done, f.store.get(t).?.state);
    {
        const d = try f.tmp.dir.readFileAlloc(io, "CHANGELOG.md", alloc, .unlimited);
        defer alloc.free(d);
        try testing.expectEqualStrings("# Changelog\n", d);
    }

    // Real run: appended after the header, under a `## YYYY-MM-DD` heading.
    try f.run(&.{"archive"});
    try testing.expect(std.mem.find(u8, f.out.items, "archived 1 task") != null);
    {
        const d = try f.tmp.dir.readFileAlloc(io, "CHANGELOG.md", alloc, .unlimited);
        defer alloc.free(d);
        try testing.expect(std.mem.startsWith(u8, d, "# Changelog\n\n## "));
        try testing.expect(std.mem.find(u8, d, "- done item") != null);
    }

    // A second run appends again — the first run's records survive.
    try f.store.append(.{ .setState = .{ .id = u, .state = .done } });
    try f.run(&.{"archive"});
    {
        const d = try f.tmp.dir.readFileAlloc(io, "CHANGELOG.md", alloc, .unlimited);
        defer alloc.free(d);
        try testing.expect(std.mem.find(u8, d, "- done item") != null);
        try testing.expect(std.mem.find(u8, d, "- later item") != null);
    }
}

// --------------------------------------------- 01M2F8GBQ: per-task changelog destinations

test "archive: archive.routes sends a matching-tagged task to its own file; an unmatched task still lands in archive.out" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Shaped after CLAUDE.md's ruled split (Enix): prism-LIBRARY work
    // (gated by host tests + a cross-build) graduates to its own changelog,
    // while ordinary Enix-side adoption work graduates to the main one --
    // in the SAME archive run, with no manual --tag split.
    const lib = mintId();
    const adoption = mintId();
    try f.store.append(.{ .add = .{ .id = lib, .title = "prism library fix", .tags = &.{"prism-lib"} } });
    try f.store.append(.{ .add = .{ .id = adoption, .title = "wire prism into the WM demo" } });
    try f.store.append(.{ .setState = .{ .id = lib, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = adoption, .state = .done } });

    f.store.config.archive_out = "docs/CHANGELOG.md";
    f.store.config.archive_routes = &.{
        .{ .tag = "prism-lib", .out = "annex/prism/CHANGELOG.md" },
    };

    try f.run(&.{"archive"});
    try testing.expectEqual(tracker.State.archived, f.store.get(lib).?.state);
    try testing.expectEqual(tracker.State.archived, f.store.get(adoption).?.state);

    {
        const d = try f.tmp.dir.readFileAlloc(io, "annex/prism/CHANGELOG.md", alloc, .unlimited);
        defer alloc.free(d);
        try testing.expect(std.mem.find(u8, d, "- prism library fix") != null);
        try testing.expect(std.mem.find(u8, d, "wire prism") == null);
    }
    {
        const d = try f.tmp.dir.readFileAlloc(io, "docs/CHANGELOG.md", alloc, .unlimited);
        defer alloc.free(d);
        try testing.expect(std.mem.find(u8, d, "- wire prism into the WM demo") != null);
        try testing.expect(std.mem.find(u8, d, "prism library fix") == null);
    }
}

test "archive: a failed group append does not drop later groups; first error returned, summary claims only written files" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "group a item", .tags = &.{"ga"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "group b item", .tags = &.{"gb"} } });
    try f.store.append(.{ .setState = .{ .id = a, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = b, .state = .done } });

    try f.tmp.dir.createDirPath(io, "adir");
    f.store.config.archive_routes = &.{
        .{ .tag = "ga", .out = "adir" },
        .{ .tag = "gb", .out = "B.md" },
    };

    const e = f.runExpectErr(&.{"archive"});
    try testing.expectEqual(@as(anyerror, error.IsDir), e);
    try testing.expect(std.mem.find(u8, f.out.items, "- group a item") != null);
    {
        const d = try f.tmp.dir.readFileAlloc(io, "B.md", alloc, .unlimited);
        defer alloc.free(d);
        try testing.expect(std.mem.find(u8, d, "- group b item") != null);
    }
    try testing.expect(std.mem.find(u8, f.out.items, "appended -> B.md") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "appended -> adir") == null);
}

test "archive: an explicit --out overrides every configured route -- everything lands in one file" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const lib = mintId();
    try f.store.append(.{ .add = .{ .id = lib, .title = "prism library fix", .tags = &.{"prism-lib"} } });
    try f.store.append(.{ .setState = .{ .id = lib, .state = .done } });

    f.store.config.archive_routes = &.{
        .{ .tag = "prism-lib", .out = "annex/prism/CHANGELOG.md" },
    };

    try f.run(&.{ "archive", "--out", "ONE.md" });
    try f.tmp.dir.access(io, "ONE.md", .{});
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "annex/prism/CHANGELOG.md", .{}));
}

test "archive: a task matching TWO configured routes is a hard error naming both -- nothing is archived" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const both = mintId();
    const clean = mintId();
    try f.store.append(.{ .add = .{ .id = both, .title = "ambiguous task", .tags = &.{ "prism-lib", "cabi-lib" } } });
    try f.store.append(.{ .add = .{ .id = clean, .title = "clean one" } });
    try f.store.append(.{ .setState = .{ .id = both, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = clean, .state = .done } });

    f.store.config.archive_routes = &.{
        .{ .tag = "prism-lib", .out = "annex/prism/CHANGELOG.md" },
        .{ .tag = "cabi-lib", .out = "annex/cabi/CHANGELOG.md" },
    };

    const e = f.runExpectErr(&.{"archive"});
    try testing.expectEqual(@as(anyerror, error.UsageError), e);
    try testing.expect(std.mem.find(u8, f.out.items, "ambiguous task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "prism-lib") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "cabi-lib") != null);
    try testing.expectEqual(tracker.State.done, f.store.get(both).?.state);
    try testing.expectEqual(tracker.State.done, f.store.get(clean).?.state);
}

test "archive --dry-run with routes: each destination previews separately labeled; no file is touched" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const lib = mintId();
    const adoption = mintId();
    try f.store.append(.{ .add = .{ .id = lib, .title = "prism library fix", .tags = &.{"prism-lib"} } });
    try f.store.append(.{ .add = .{ .id = adoption, .title = "wire prism into the WM demo" } });
    try f.store.append(.{ .setState = .{ .id = lib, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = adoption, .state = .done } });

    f.store.config.archive_out = "docs/CHANGELOG.md";
    f.store.config.archive_routes = &.{
        .{ .tag = "prism-lib", .out = "annex/prism/CHANGELOG.md" },
    };

    try f.run(&.{ "archive", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "annex/prism/CHANGELOG.md") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "docs/CHANGELOG.md") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "- prism library fix") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "- wire prism into the WM demo") != null);

    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "annex/prism/CHANGELOG.md", .{}));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "docs/CHANGELOG.md", .{}));
    try testing.expectEqual(tracker.State.done, f.store.get(lib).?.state);
    try testing.expectEqual(tracker.State.done, f.store.get(adoption).?.state);
}

test "loadConfig parses render/archive out; malformed sets config_malformed" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);

    // A valid config round-trips into the typed fields.
    try sub.writeFile(io, .{
        .sub_path = "config.json",
        .data = "{ \"render\": { \"out\": \"R.md\" }, \"archive\": { \"out\": \"C.md\" } }",
        .flags = .{},
    });
    try f.store.loadConfig();
    try testing.expect(!f.store.config_malformed);
    try testing.expectEqualStrings("R.md", f.store.config.render_out.?);
    try testing.expectEqualStrings("C.md", f.store.config.archive_out.?);

    // Junk sets the flag and never faults the command.
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ not json", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(f.store.config_malformed);

    // A later good read clears the flag (cmdConfig reloads after writing).
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{}", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(!f.store.config_malformed);
    try testing.expect(!f.store.config_unreadable);
}

test "loadConfig parses archive.routes; a non-string value is skipped, not fatal; absent section is empty" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);

    try sub.writeFile(io, .{
        .sub_path = "config.json",
        .data = "{ \"archive\": { \"out\": \"C.md\", \"routes\": { \"prism-lib\": \"annex/prism/CHANGELOG.md\", \"bad\": 5 } } }",
        .flags = .{},
    });
    try f.store.loadConfig();
    try testing.expect(!f.store.config_malformed);
    try testing.expectEqual(@as(usize, 1), f.store.config.archive_routes.len);
    try testing.expectEqualStrings("prism-lib", f.store.config.archive_routes[0].tag);
    try testing.expectEqualStrings("annex/prism/CHANGELOG.md", f.store.config.archive_routes[0].out);

    // Absent section -> empty, not an error -- the "no extra destinations
    // configured" default that keeps a single-changelog repo unchanged.
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{}", .flags = .{} });
    try f.store.loadConfig();
    try testing.expectEqual(@as(usize, 0), f.store.config.archive_routes.len);
}

test "loadConfig: add.arcless — absent/warn/typo default to false (warn); exactly \"error\" is true" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);

    // No config at all: the safe default.
    try testing.expect(!f.store.config.add_arcless_error);

    // Explicit "warn" -> false.
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"add\": { \"arcless\": \"warn\" } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(!f.store.config.add_arcless_error);

    // A typo/unknown value degrades to the safe default, not a hard error.
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"add\": { \"arcless\": \"eror\" } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(!f.store.config.add_arcless_error);

    // Exactly "error" escalates.
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"add\": { \"arcless\": \"error\" } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(f.store.config.add_arcless_error);
}

// --------------------------------------------- per-verb --help (agent exploration)

test "every verb supports --help/-h and add --help mints no task" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Every verb in the dispatch table, so a new verb without a help entry is caught.
    for (cli.Cli.verbs) |verb| {
        const v = verb.name;
        // `trk <verb> --help` prints that verb's synopsis (starts "trk <verb>"),
        // NOT the generic overview.
        var buf: [64]u8 = undefined;
        const prefix = try std.mem.print(&buf, "trk {s}", .{v});
        try f.run(&.{ v, "--help" });
        try testing.expect(std.mem.find(u8, f.out.items, prefix) != null);
        try testing.expect(std.mem.find(u8, f.out.items, "an in-repo issue tracker") == null);
        // `-h` is identical.
        try f.run(&.{ v, "-h" });
        try testing.expect(std.mem.find(u8, f.out.items, prefix) != null);
    }

    // The trap this closes: `trk add --help` explains, it does NOT mint a task
    // titled "--help".
    try f.run(&.{ "add", "--help" });
    try testing.expectEqual(@as(usize, 0), f.store.count());

    // `trk help <verb>` routes to the same per-verb help.
    try f.run(&.{ "help", "render" });
    try testing.expect(std.mem.find(u8, f.out.items, "trk render") != null);

    // Bare `trk help` / `trk --help` still shows the overview.
    try f.run(&.{"help"});
    try testing.expect(std.mem.find(u8, f.out.items, "an in-repo issue tracker") != null);

    // An unknown verb's help falls back to the overview (never errors).
    try f.run(&.{ "help", "nonsense" });
    try testing.expect(std.mem.find(u8, f.out.items, "an in-repo issue tracker") != null);
}

test "the help overview lists every verb in the table" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try f.run(&.{"help"});
    for (cli.Cli.verbs) |v| {
        // The name must end the token: `trk in` is not satisfied by `trk init`.
        var found = false;
        for ([_][]const u8{ " ", "\n" }) |end| {
            const want = try std.fmt.allocPrint(testing.allocator, "\n  trk {s}{s}", .{ v.name, end });
            defer testing.allocator.free(want);
            if (std.mem.find(u8, f.out.items, want) != null) found = true;
        }
        if (!found) {
            std.debug.print("overview omits verb {s}\n", .{v.name});
            return error.TestUnexpectedResult;
        }
    }
}

test "trk edit: no flags is a usage error" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "T" } });
    const e = f.runExpectErr(&.{ "edit", &task.text });
    try testing.expectEqual(cli.CliError.UsageError, e);
}

test "trk edit: last-write-wins on title — two setTitle events, final is second" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "v1" } });
    try f.run(&.{ "edit", &task.text, "--title", "v2" });
    try f.run(&.{ "edit", &task.text, "--title", "v3" });
    try testing.expectEqualStrings("v3", f.store.get(task).?.title);
}

// ----------------------------------------------------------- log (Wave 5)

test "trk log: shows events; per-id filter; --limit" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Task A" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "Task B" } });
    try f.store.append(.{ .setState = .{ .id = b, .state = .done } });

    // trk log: shows all events (at least one entry per append above).
    try f.run(&.{"log"});
    try testing.expect(std.mem.find(u8, f.out.items, "add:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Task A") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Task B") != null);

    // trk log <b>: shows only Task B events.
    try f.run(&.{ "log", &b.text });
    try testing.expect(std.mem.find(u8, f.out.items, "Task B") != null);
    // "Task A" must NOT appear (it's a different task's add event).
    try testing.expect(std.mem.find(u8, f.out.items, "Task A") == null);

    // trk log --limit 1: shows exactly 1 line.
    try f.run(&.{ "log", "--limit", "1" });
    const line_count = std.mem.count(u8, f.out.items, "\n");
    try testing.expectEqual(@as(usize, 1), line_count);
}

test "trk log: empty store prints (no events)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{"log"});
    try testing.expect(std.mem.find(u8, f.out.items, "no events") != null);
}

test "trk log: unknown id errors cleanly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const e = f.runExpectErr(&.{ "log", "ZZZZZZ" });
    try testing.expectEqual(cli.CliError.NoSuchId, e);
}

test "add --doc and edit --add-doc attach doc-refs; resolved via registry" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "doc", "set", "ds", "docs/design/issue-tracker.md" });

    // add with an inline doc-ref carrying a section anchor
    try f.run(&.{ "add", "task one", "--doc", "ds#storage" });
    try f.run(&.{"render"});
    try testing.expect(std.mem.find(u8, f.out.items, "docs/design/issue-tracker.md#storage") != null);

    // edit --add-doc on a second task (its full id is the quiet add output)
    try f.run(&.{ "add", "task two" });
    var idbuf: [ulid.len]u8 = undefined;
    @memcpy(&idbuf, f.out.items[0..ulid.len]);
    try f.run(&.{ "edit", &idbuf, "--add-doc", "ds" });
    try f.run(&.{ "show", &idbuf });
    try testing.expect(std.mem.find(u8, f.out.items, "docs/design/issue-tracker.md") != null);

    // edit with no flags still errors
    const e = f.runExpectErr(&.{ "edit", &idbuf });
    try testing.expectEqual(cli.CliError.UsageError, e);
}

// ----------------------------------------------------------- undep

test "undep: removes an existing needs edge" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "B" } });
    try f.store.append(.{ .dep = .{ .from = a, .to = b } }); // a needs b

    // Confirm edge present.
    var found = false;
    for (f.store.needs.items) |e| if (e.from.eql(a) and e.to.eql(b)) {
        found = true;
    };
    try testing.expect(found);

    // undep removes it.
    try f.run(&.{ "undep", &a.text, "--needs", &b.text });
    try testing.expect(std.mem.find(u8, f.out.items, "no longer needs") != null);

    var still = false;
    for (f.store.needs.items) |e| if (e.from.eql(a) and e.to.eql(b)) {
        still = true;
    };
    try testing.expect(!still);

    // a is now unblocked (no prereqs).
    const ready = try f.store.next(alloc);
    defer alloc.free(ready);
    var a_ready = false;
    for (ready) |id| if (id.eql(a)) {
        a_ready = true;
    };
    try testing.expect(a_ready);
}

test "undep: no-op on a non-existent edge" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "B" } });
    // No dep edge — undep is a no-op, must not error.
    try f.run(&.{ "undep", &a.text, "--needs", &b.text });
    try testing.expect(std.mem.find(u8, f.out.items, "no longer needs") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "no such edge in this tree; removal recorded") != null);
    try testing.expectEqual(@as(usize, 0), f.store.needs.items.len);
}

// ----------------------------------------------------------- unin

test "unin: removes an existing in edge" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const task = mintId();
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "T" } });
    try f.store.append(.{ .add = .{ .id = arc, .title = "A" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = task, .arc = arc, .seq = 0 } });

    var found = false;
    for (f.store.ins.items) |e| if (e.task.eql(task) and e.arc.eql(arc)) {
        found = true;
    };
    try testing.expect(found);

    try f.run(&.{ "unin", &task.text, &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "no longer in") != null);

    var still = false;
    for (f.store.ins.items) |e| if (e.task.eql(task) and e.arc.eql(arc)) {
        still = true;
    };
    try testing.expect(!still);
}

test "unin: leaves an UNRELATED in edge alone (no over-removal)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t1 = mintId();
    const t2 = mintId();
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = t1, .title = "T1" } });
    try f.store.append(.{ .add = .{ .id = t2, .title = "T2" } });
    try f.store.append(.{ .add = .{ .id = arc, .title = "A" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = t1, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = t2, .arc = arc, .seq = 0 } });

    try f.run(&.{ "unin", &t1.text, &arc.text });

    var t1_present = false;
    var t2_present = false;
    for (f.store.ins.items) |e| {
        if (e.task.eql(t1) and e.arc.eql(arc)) t1_present = true;
        if (e.task.eql(t2) and e.arc.eql(arc)) t2_present = true;
    }
    try testing.expect(!t1_present);
    try testing.expect(t2_present); // untouched
}

test "unin: no-op on a non-existent edge" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const task = mintId();
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "T" } });
    try f.store.append(.{ .add = .{ .id = arc, .title = "A" } });
    // No in edge — unin is a no-op, must not error.
    try f.run(&.{ "unin", &task.text, &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "no longer in") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "no such edge in this tree; removal recorded") != null);
    try testing.expectEqual(@as(usize, 0), f.store.ins.items.len);
}

test "unin: wrong argument count is a usage error" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const e = f.runExpectErr(&.{"unin"});
    try testing.expectEqual(cli.CliError.UsageError, e);
}

// ------------------------------------------------- in: self-membership + swap recovery

test "in <task> <arc> --seq N: records the position; a non-number is BadNumber; wrong argument counts are usage errors" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc root" } });
    try f.store.append(.{ .add = .{ .id = t, .title = "Member" } });
    try f.run(&.{ "arc", &arc.text });

    try f.run(&.{ "in", &t.text, &arc.text, "--seq", "7" });
    try testing.expectEqual(@as(usize, 1), f.store.ins.items.len);
    try testing.expectEqual(@as(i32, 7), f.store.ins.items[0].seq);

    const before = f.store.ins.items.len;
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "in", &t.text, &arc.text, "--seq", "seven" }));
    try testing.expect(std.mem.find(u8, f.out.items, "'seven' is not a number") != null);
    try testing.expectEqual(@as(anyerror, error.MissingArgument), f.runExpectErr(&.{ "in", &t.text, &arc.text, "--seq" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "in", &t.text }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{"in"}));
    try testing.expectEqual(@as(anyerror, error.UnknownFlag), f.runExpectErr(&.{ "in", &t.text, &arc.text, "extra" }));
    try testing.expectEqual(before, f.store.ins.items.len);
}

test "in: rejects task == arc with a clear self-membership message (not the generic cycle text)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const x = mintId();
    try f.store.append(.{ .add = .{ .id = x, .title = "X" } });

    const e = f.runExpectErr(&.{ "in", &x.text, &x.text });
    try testing.expectEqual(cli.CliError.DependencyCycle, e);
    try testing.expect(std.mem.find(u8, f.out.items, "cannot be a member of itself") != null);
    try testing.expectEqual(@as(usize, 0), f.store.ins.items.len);
}

test "in: a swapped-argument mistake against an UNDECLARED target now fails outright (01KYTFRD7) — no unin needed" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc_id = mintId();
    const task_id = mintId();
    try f.store.append(.{ .add = .{ .id = arc_id, .title = "Arc" } });
    try f.store.append(.{ .add = .{ .id = task_id, .title = "Task" } });

    // The mistake: `trk in <arc> <task>` instead of `<task> <arc>`. Under the
    // OLD in-edge inference this silently minted task_id as a spurious arc;
    // now it is refused — task_id was never declared.
    const e = f.runExpectErr(&.{ "in", &arc_id.text, &task_id.text });
    try testing.expectEqual(cli.CliError.UndeclaredArc, e);
    try testing.expect(!f.store.isArc(task_id)); // never wrongly became an arc
    try testing.expectEqual(@as(usize, 0), f.store.ins.items.len); // no edge to recover from

    // Declaring the REAL arc first, then the correct edge, applies cleanly —
    // no `unin` recovery step needed for this shape.
    try f.run(&.{ "arc", &arc_id.text });
    try f.run(&.{ "in", &task_id.text, &arc_id.text });
    var found = false;
    for (f.store.ins.items) |ev| if (ev.task.eql(task_id) and ev.arc.eql(arc_id)) {
        found = true;
    };
    try testing.expect(found);
}

test "unin: still needed for a wrong-direction `in` BETWEEN TWO ALREADY-DECLARED arcs" {
    // The declared-arc gate closes the "mint a spurious arc" shape (above),
    // but not every swap: if BOTH ids already independently satisfy isArc
    // (legitimate nested-arc authoring), a swapped `trk in <B> <A>` instead
    // of `<A> <B>` still passes the gate and still writes the wrong-direction
    // edge — `unin` remains the general recovery mechanism for that case.
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const outer = mintId();
    const inner = mintId();
    try f.store.append(.{ .add = .{ .id = outer, .title = "Outer arc" } });
    try f.store.append(.{ .add = .{ .id = inner, .title = "Inner arc" } });
    try f.run(&.{ "arc", &outer.text });
    try f.run(&.{ "arc", &inner.text });

    // Intended: inner in outer. Mistake: outer in inner (swapped) — passes,
    // since both ids are declared arcs.
    try f.run(&.{ "in", &outer.text, &inner.text });
    var wrong_direction = false;
    for (f.store.ins.items) |ev| if (ev.task.eql(outer) and ev.arc.eql(inner)) {
        wrong_direction = true;
    };
    try testing.expect(wrong_direction);

    // Recovery: unin with the SAME (wrong-order) args, then the correct edge.
    try f.run(&.{ "unin", &outer.text, &inner.text });
    try testing.expectEqual(@as(usize, 0), f.store.ins.items.len);

    try f.run(&.{ "in", &inner.text, &outer.text });
    var found = false;
    for (f.store.ins.items) |ev| if (ev.task.eql(inner) and ev.arc.eql(outer)) {
        found = true;
    };
    try testing.expect(found);
}

// ----------------------------------------------------------- show --body

test "show --body prints the raw body verbatim: no header, no indent" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // A body that would be corrupted by de-indenting display output: blank
    // lines and lines that already start with spaces.
    const body = "line one\n  already indented\n\nlast";
    try f.run(&.{ "add", "Bodied", "--body", body });
    const id = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);

    try f.run(&.{ "show", &id.text, "--body" });
    try testing.expectEqualStrings("line one\n  already indented\n\nlast\n", f.out.items);

    // The round-trip is lossless: `$(trk show <id> --body)` strips the trailing
    // newline, and re-editing with that value leaves the body unchanged.
    try f.run(&.{ "edit", &id.text, "--replace-body", body });
    try f.run(&.{ "show", &id.text, "--body" });
    try testing.expectEqualStrings("line one\n  already indented\n\nlast\n", f.out.items);
}

test "show --body | edit --replace-body - is byte-exact for bodies ending in \\n, and CRLF stdin strips one CRLF" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const bodies = [_][]const u8{ "para\n", "para\n\n", "para" };
    for (bodies) |body| {
        const task = mintId();
        try f.store.append(.{ .add = .{ .id = task, .title = "t", .body = body } });
        try f.run(&.{ "show", &task.text, "--body" });
        // Exactly one `\n` added, always.
        try testing.expect(f.out.items.len >= 1);
        try testing.expectEqualStrings(body, f.out.items[0 .. f.out.items.len - 1]);
        try testing.expectEqual(@as(u8, '\n'), f.out.items[f.out.items.len - 1]);

        try f.tmp.dir.writeFile(io, .{ .sub_path = "rt.txt", .data = f.out.items });
        const in = try f.tmp.dir.openFile(io, "rt.txt", .{});
        defer in.close(io);
        f.c.stdin = in;
        try f.run(&.{ "edit", &task.text, "--replace-body", "-" });
        f.c.stdin = null;
        try testing.expectEqualStrings(body, f.store.get(task).?.body);
    }

    // CRLF stdin: exactly one "\r\n" is stripped.
    const t2 = mintId();
    try f.store.append(.{ .add = .{ .id = t2, .title = "t" } });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "x\r\n" });
    const in2 = try f.tmp.dir.openFile(io, "crlf.txt", .{});
    defer in2.close(io);
    f.c.stdin = in2;
    try f.run(&.{ "edit", &t2.text, "--replace-body", "-" });
    f.c.stdin = null;
    try testing.expectEqualStrings("x", f.store.get(t2).?.body);
}

test "show: an open decision reads [?] in prereqs, dependents; a ruled one says ruled, an open one says awaiting" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const work = mintId();
    const dec = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "Waiting work" } });
    try f.store.append(.{ .add = .{ .id = dec, .title = "Which way?" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = dec, .declared = true } });
    try f.store.append(.{ .dep = .{ .from = work, .to = dec } });

    try f.run(&.{ "show", &work.text });
    try testing.expect(std.mem.find(u8, f.out.items, "  [?] ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "[ ] ") == null);

    try f.run(&.{ "show", &dec.text });
    // The decision's own dependents list shows the (ordinary) waiting task.
    try testing.expect(std.mem.find(u8, f.out.items, "DECISION — a fork awaiting a ruling\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "ruled") == null);

    try f.store.append(.{ .setState = .{ .id = dec, .state = .done } });
    try f.run(&.{ "show", &dec.text });
    try testing.expect(std.mem.find(u8, f.out.items, "DECISION — ruled (done)\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "awaiting a ruling") == null);
}

test "show --body on an empty body prints nothing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "add", "Empty" });
    const id = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
    try f.run(&.{ "show", &id.text, "--body" });
    try testing.expectEqualStrings("", f.out.items);
}

// ----------------------------------------------------------- doc unset

test "doc unset unregisters: resolve fails, list hides, re-set revives" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "doc", "set", "design", "docs/design.md" });
    try f.run(&.{ "doc", "resolve", "design" });
    try testing.expectEqualStrings("docs/design.md\n", f.out.items);

    try f.run(&.{ "doc", "unset", "design" });
    try testing.expect(std.mem.find(u8, f.out.items, "unregistered") != null);

    try testing.expectEqual(cli.CliError.NoSuchId, f.runExpectErr(&.{ "doc", "resolve", "design" }));
    try f.run(&.{ "doc", "list" });
    try testing.expectEqualStrings("(no doc paths registered)\n", f.out.items);

    // Idempotent: unsetting an unregistered id is a clean no-op.
    try f.run(&.{ "doc", "unset", "design" });

    // A later set revives the mapping (last-write-wins).
    try f.run(&.{ "doc", "set", "design", "docs/new.md" });
    try f.run(&.{ "doc", "resolve", "design" });
    try testing.expectEqualStrings("docs/new.md\n", f.out.items);
}

// ----------------------------------------------------------- arc declaration

test "trk arc declares a zero-member arc; --undo retracts it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Goal, no work yet" } });
    try testing.expect(!f.store.isArc(a));

    try f.run(&.{ "arc", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "declared an arc") != null);
    try testing.expect(f.store.isArc(a));

    // It renders its own section even with zero members.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try f.c.renderMarkdown(&buf, false);
    try testing.expect(std.mem.find(u8, buf.items, "## Goal, no work yet") != null);
    try testing.expect(std.mem.find(u8, buf.items, "## Arc-less") == null);

    try f.run(&.{ "arc", &a.text, "--undo" });
    try testing.expect(std.mem.find(u8, f.out.items, "retracted") != null);
    try testing.expect(!f.store.isArc(a));

    // Unknown flag / usage errors.
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "arc", &a.text, "--bogus" }));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{"arc"}));
}

test "trk arc --standing: declares in the same act, excludes from next, --standing --undo keeps the arc" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Housekeeping / held branches" } });
    try testing.expect(!f.store.isArc(a));
    try testing.expect(!f.store.isStanding(a));

    // --standing on a not-yet-declared task declares it AND marks standing.
    try f.run(&.{ "arc", &a.text, "--standing" });
    try testing.expect(std.mem.find(u8, f.out.items, "declared an arc and marked standing") != null);
    try testing.expect(f.store.isArc(a));
    try testing.expect(f.store.isStanding(a));

    // A drained standing arc never surfaces in `next`.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "Housekeeping") == null);

    // It still renders its own section (not "reading as unfinished" via a
    // stray Arc-less bullet, and not silently omitted either).
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try f.c.renderMarkdown(&buf, false);
    try testing.expect(std.mem.find(u8, buf.items, "## Housekeeping / held branches") != null);

    // --standing --undo clears JUST the standing mark; the arc declaration survives.
    try f.run(&.{ "arc", &a.text, "--standing", "--undo" });
    try testing.expect(std.mem.find(u8, f.out.items, "standing mark retracted") != null);
    try testing.expect(f.store.isArc(a));
    try testing.expect(!f.store.isStanding(a));
    // Now a drained (still zero-member) arc surfaces as the ordinary close-out prompt.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "Housekeeping") != null);

    // Re-mark standing, then retract the arc declaration outright: the
    // standing mark must not survive orphaned.
    try f.run(&.{ "arc", &a.text, "--standing" });
    try f.run(&.{ "arc", &a.text, "--undo" });
    try testing.expect(!f.store.isArc(a));
    try testing.expect(!f.store.isStanding(a));
}

test "trk add --arc declares the new task itself in one step" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "add", "Ship v2", "--arc" });
    const id = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
    try testing.expect(f.store.isArc(id));
    // --arc needs no other arc to exist -> no arc-less warning either.
    try testing.expectEqual(@as(usize, 0), f.warn.items.len);
}

test "trk add with neither --in nor --arc warns to stderr, NEVER pollutes stdout" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "add", "Orphan task" });
    // stdout (`out`) is EXACTLY the scriptable ULID + newline — the warning
    // must not have leaked in.
    try testing.expectEqual(@as(usize, ulid.len + 1), f.out.items.len);
    const id = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
    // The warning lands on the separate stderr-bound buffer instead, naming
    // the new task by its (short) id.
    try testing.expect(std.mem.find(u8, f.warn.items, "no arc") != null);
    var sb: [ulid.len]u8 = undefined;
    const short = try f.c.shortId(id, &sb);
    try testing.expect(std.mem.find(u8, f.warn.items, short) != null);

    // --in or --arc silences it.
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.run(&.{ "add", "Sorted task", "--in", &arc.text });
    try testing.expectEqual(@as(usize, 0), f.warn.items.len);
}

test "config add.arcless = \"error\" refuses an arc-less add outright; no task minted" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"add\": { \"arcless\": \"error\" } }", .flags = .{} });
    try f.store.loadConfig();

    const before = f.store.count();
    const e = f.runExpectErr(&.{ "add", "Would be orphaned" });
    try testing.expectEqual(cli.CliError.NoArc, e);
    try testing.expectEqual(before, f.store.count()); // nothing minted
    try testing.expectEqual(@as(usize, 0), f.warn.items.len); // error path, not warn

    // --arc still succeeds under the same config.
    try f.run(&.{ "add", "Declared fine", "--arc" });
    try testing.expectEqual(before + 1, f.store.count());
}

test "trk add --tag arc: / trk edit --add-tag arc: warn to stderr but still write the tag" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "add", "Legacy-style", "--tag", "arc:legacy", "--arc" });
    const id = try ulid.parse(f.out.items[0..@min(f.out.items.len, ulid.len)]);
    try testing.expect(std.mem.find(u8, f.warn.items, "DEPRECATED") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "trk arc") != null);
    try testing.expectEqualStrings("arc:legacy", f.store.get(id).?.tags.items[0]); // still written

    try f.run(&.{ "edit", &id.text, "--add-tag", "arc:other" });
    try testing.expect(std.mem.find(u8, f.warn.items, "DEPRECATED") != null);

    // A normal tag never triggers it.
    try f.run(&.{ "edit", &id.text, "--add-tag", "priority-1" });
    try testing.expectEqual(@as(usize, 0), f.warn.items.len);
}

test "trk list --no-arc: composes with --state/--tag, mutually exclusive with --arc" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const member = mintId();
    const orphan_open = mintId();
    const orphan_done = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc" } });
    try f.store.append(.{ .add = .{ .id = member, .title = "Member" } });
    try f.store.append(.{ .add = .{ .id = orphan_open, .title = "Orphan open", .tags = &.{"net"} } });
    try f.store.append(.{ .add = .{ .id = orphan_done, .title = "Orphan done" } });
    try f.store.append(.{ .setState = .{ .id = orphan_done, .state = .done } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });

    try f.run(&.{ "list", "--no-arc" });
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan open") != null);
    // Completed work is hidden by default now (01M2VPC6K) — `--all` is the union.
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan done") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "Arc") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "Member") == null);

    try f.run(&.{ "list", "--no-arc", "--all" });
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan done") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Arc") == null);

    // Composes with --state.
    try f.run(&.{ "list", "--no-arc", "--state", "open" });
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan done") == null);

    // Composes with --tag.
    try f.run(&.{ "list", "--no-arc", "--tag", "net" });
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Orphan done") == null);

    // Mutually exclusive with --arc.
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "list", "--no-arc", "--arc", &arc.text }));
}

test "render header: arc-less drift count matches actual arc-less remaining tasks" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var buf0: std.ArrayList(u8) = .empty;
    defer buf0.deinit(alloc);
    try f.c.renderMarkdown(&buf0, false);
    try testing.expect(std.mem.find(u8, buf0.items, "Arc-less drift: 0 remaining task") != null);

    const arc = mintId();
    const member = mintId();
    const orphan = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc" } });
    try f.store.append(.{ .add = .{ .id = member, .title = "Member" } });
    try f.store.append(.{ .add = .{ .id = orphan, .title = "Orphan" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });

    var buf1: std.ArrayList(u8) = .empty;
    defer buf1.deinit(alloc);
    try f.c.renderMarkdown(&buf1, false);
    try testing.expect(std.mem.find(u8, buf1.items, "Arc-less drift: 1 remaining task") != null);

    // A done arc-less task is finished, not drift — doesn't bump the count.
    try f.store.append(.{ .setState = .{ .id = orphan, .state = .done } });
    var buf2: std.ArrayList(u8) = .empty;
    defer buf2.deinit(alloc);
    try f.c.renderMarkdown(&buf2, false);
    try testing.expect(std.mem.find(u8, buf2.items, "Arc-less drift: 0 remaining task") != null);
}

test "trk migrate-arcs converts arc: tags to declarations, strips the tag, is idempotent" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b = mintId();
    const plain = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Legacy A", .tags = &.{ "arc:display", "keep-me" } } });
    try f.store.append(.{ .add = .{ .id = b, .title = "Legacy B", .tags = &.{"arc:net"} } });
    try f.store.append(.{ .add = .{ .id = plain, .title = "Plain", .tags = &.{"keep-me"} } });

    // Already an arc pre-migration, via the legacy tag back-compat path in
    // `isArc` — exactly why the migration exists (to move it off that path).
    try testing.expect(f.store.isArc(a));
    try testing.expect(!f.store.declared_arcs.contains(a.text)); // not YET a real declaration

    try f.run(&.{"migrate-arcs"});
    try testing.expect(std.mem.find(u8, f.out.items, "2 task(s) migrated") != null);

    // Still an arc post-migration, but now via a REAL declaration — the tag
    // that used to carry it is gone (checked below), so this can't be the
    // legacy fallback path anymore.
    try testing.expect(f.store.isArc(a));
    try testing.expect(f.store.declared_arcs.contains(a.text));
    try testing.expect(f.store.isArc(b));
    // The legacy tag is stripped; an unrelated tag survives.
    const ta = f.store.get(a).?;
    try testing.expectEqual(@as(usize, 1), ta.tags.items.len);
    try testing.expectEqualStrings("keep-me", ta.tags.items[0]);
    // `plain` was never tagged arc: — untouched.
    try testing.expect(!f.store.isArc(plain));

    // Idempotent: a second run finds nothing (the tags are already gone).
    try f.run(&.{"migrate-arcs"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing to migrate") != null);
    // Declarations (and the survivor tag) are untouched by the no-op re-run.
    try testing.expect(f.store.isArc(a));
    try testing.expectEqualStrings("keep-me", f.store.get(a).?.tags.items[0]);

    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "migrate-arcs", "extra" }));
}

test "trk migrate-shorts rejects an unrecognized argument (it now optionally takes --min, so this is UnknownFlag, matching cmdArc/cmdIn's convention for a stray token)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "migrate-shorts", "extra" }));
}

// ----------------------------------------------------------- trk stale (git-log cross-reference)

test "trk stale: finds open and leased tasks cited in a landed commit; excludes submitted and never-cited" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const cited_open = mintId();
    const cited_submitted = mintId();
    const cited_leased = mintId();
    const uncited_open = mintId();
    try f.store.append(.{ .add = .{ .id = cited_open, .title = "orphaned close" } });
    try f.store.append(.{ .add = .{ .id = cited_submitted, .title = "already submitted" } });
    try f.store.append(.{ .setState = .{ .id = cited_submitted, .state = .submitted } });
    try f.store.append(.{ .add = .{ .id = cited_leased, .title = "stranded lease" } });
    try f.store.append(.{ .setState = .{ .id = cited_leased, .state = .claimed, .holder = "lane-1" } });
    try f.store.append(.{ .add = .{ .id = uncited_open, .title = "never mentioned" } });

    var sb1: [ulid.len]u8 = undefined;
    const short1 = try alloc.dupe(u8, try f.c.shortId(cited_open, &sb1));
    defer alloc.free(short1);
    var sb2: [ulid.len]u8 = undefined;
    const short2 = try alloc.dupe(u8, try f.c.shortId(cited_submitted, &sb2));
    defer alloc.free(short2);
    var sb3: [ulid.len]u8 = undefined;
    const short3 = try alloc.dupe(u8, try f.c.shortId(cited_leased, &sb3));
    defer alloc.free(short3);

    // A real git repo rooted at the fixture's own tmpDir — the SAME dir
    // `cmdStale` resolves via `self.dir`, so this exercises the real spawn.
    try support.gitInit(alloc, f.tmp.dir);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", "unrelated setup commit" });
    const msg1 = try alloc.print("merge({s}): completes the orphaned close", .{short1});
    defer alloc.free(msg1);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", msg1 });
    const msg2 = try alloc.print("feat({s}): work that was already submitted", .{short2});
    defer alloc.free(msg2);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", msg2 });
    const msg3 = try alloc.print("merge({s}): lane merged without submitting", .{short3});
    defer alloc.free(msg3);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", msg3 });

    try f.run(&.{"stale"});
    try testing.expect(std.mem.find(u8, f.out.items, "orphaned close") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "[c] ") != null); // leased: included, marked
    try testing.expect(std.mem.find(u8, f.out.items, "stranded lease") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "already submitted") == null); // submitted: excluded
    try testing.expect(std.mem.find(u8, f.out.items, "never mentioned") == null); // never cited
    try testing.expect(std.mem.find(u8, f.out.items, "2 open or claimed task(s)") != null);

    // Extra args rejected cleanly.
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "stale", "extra" }));
}

test "trk stale: reports nothing when no open task is cited" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "never mentioned anywhere" } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", "totally unrelated" });

    try f.run(&.{"stale"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
}

// ----- trk stale-rulings (01M31D03S) -----

test "trk stale-rulings: SABOTAGE PAIR -- flags a raiser unreconciled since its decision was ruled (the 01M2GTWS2 shape), clears once its BODY is touched after; a TITLE-only touch does NOT clear it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The raiser: an ordinary open task, never touched again after it raises.
    const raiser = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "THROW THE SWITCH", .body = "what is still open is only the timing" } });

    // PAIRED NEGATIVE, wired first so it can't be the reason the positive
    // passes: an unrelated open task raising a decision that is NOT yet
    // ruled must never be flagged -- an open fork is not this check's business.
    const unrelated = mintId();
    try f.store.append(.{ .add = .{ .id = unrelated, .title = "unrelated carrier, fork still open" } });
    try f.run(&.{ "decision", "an unrelated, still-open fork", "--from", &unrelated.text });

    // Raise and rule the decision on `raiser` via the REAL `trk decision` +
    // `trk rule` sequence a session runs -- exercises cmdRule's actual
    // setBody+setState(done) pair rather than a hand-built fixture.
    try f.run(&.{ "decision", "throw when, and is the day-one loss acceptable?", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.run(&.{ "rule", &d.text, "RULED: when the work is done." });

    // RED: `raiser` has not touched its own body since -- exactly 01M2GTWS2's
    // shape. Reported AND a nonzero exit (error.StaleRulings), not just text;
    // the unrelated still-open fork's carrier must NOT appear.
    const e = f.runExpectErr(&.{"stale-rulings"});
    try testing.expectEqual(@as(anyerror, error.StaleRulings), e);
    try testing.expect(std.mem.find(u8, f.out.items, "THROW THE SWITCH") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "1 raiser task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "unrelated carrier") == null);

    // A TITLE-only touch is NOT enough to clear it -- the false-green this
    // check must avoid. Measured live: 01M2GTWS2's title WAS edited 23h after
    // its decision was ruled, and the carrier stayed unreconciled anyway (the
    // very failure 01M31D03S was filed over), so a title-inclusive form would
    // have missed the exact case that motivated this check.
    try f.run(&.{ "edit", &raiser.text, "--title", "THROW THE SWITCH (retitled, body untouched)" });
    const e2 = f.runExpectErr(&.{"stale-rulings"});
    try testing.expectEqual(@as(anyerror, error.StaleRulings), e2);

    // GREEN: an explicit BODY touch strictly after the ruling reconciles it.
    // The tick guarantees a clock gap -- `Store.append` stamps `ts` off the clock,
    // and two calls this close together can otherwise land in the same
    // millisecond, which this check's same-millisecond-still-stale rule (see
    // `cmdStaleRulings`) would then still flag.
    tick(&f);
    try f.run(&.{ "edit", &raiser.text, "--append-body", "RECONCILED: ruled by the decision above -- thrown when the work is done, not on a date." });
    try f.run(&.{"stale-rulings"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
}

test "trk stale-rulings: rejects an unknown flag; --json emits the structured fields; a later `archive` does not hide the ruling" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "stale-rulings", "--bogus" }));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "stale-rulings", "bare" }));

    const raiser = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
    try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.run(&.{ "rule", &d.text, "RULED: x." });

    const e = f.runExpectErr(&.{ "stale-rulings", "--json" });
    try testing.expectEqual(@as(anyerror, error.StaleRulings), e);
    try testing.expect(std.mem.find(u8, f.out.items, "\"raiser\":") != null);
    // The raiser's `add` carried a body, so its own ts is the body time.
    try testing.expect(std.mem.find(u8, f.out.items, "\"body_ts\":0") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"body_ts\":") != null);

    // A ruled decision later graduating to `archived` (what `trk archive`
    // does) must not erase or move the ruled-at moment `scanRulingEvents`
    // recorded off the `setState -> done` event -- `archived` is a SECOND,
    // LATER transition on the same id, and the guard in `scanRulingEvents`
    // exists precisely so it can't overwrite the first.
    tick(&f);
    try f.store.append(.{ .setState = .{ .id = d, .state = .archived } });
    const e2 = f.runExpectErr(&.{"stale-rulings"});
    try testing.expectEqual(@as(anyerror, error.StaleRulings), e2);
    try testing.expect(std.mem.find(u8, f.out.items, "carrier") != null);
}

test "trk stale-rulings: a compact keeps a reconciled raiser clean and an unreconciled one flagged (the snapshot keeps the exact ruling ts and the exact body ts)" {
    const alloc = testing.allocator;

    // Arm 1: rule, reconcile, compact -> clean, exit 0.
    {
        var f = try Fixture.init(alloc);
        defer f.deinit();
        const raiser = mintId();
        try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
        try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
        const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
        try f.run(&.{ "rule", &d.text, "RULED: x." });
        tick(&f);
        try f.run(&.{ "edit", &raiser.text, "--append-body", "RECONCILED" });
        try f.run(&.{"stale-rulings"});
        try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
        try f.run(&.{"compact"});
        try f.run(&.{"stale-rulings"});
        try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
    }

    // Arm 2: rule, compact, NOT reconciled -> still flagged.
    {
        var f = try Fixture.init(alloc);
        defer f.deinit();
        const raiser = mintId();
        try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
        try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
        const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
        tick(&f);
        try f.run(&.{ "rule", &d.text, "RULED: x." });
        try f.run(&.{"compact"});
        const e = f.runExpectErr(&.{"stale-rulings"});
        try testing.expectEqual(@as(anyerror, error.StaleRulings), e);
        try testing.expect(std.mem.find(u8, f.out.items, "carrier") != null);
    }

    // Arm 3 (the reviewer's false positive): rule, reconcile the raiser, then
    // edit the DECISION later (a non-ruling event moves its watermark past the
    // raiser's), compact. The snapshot keeps the exact ruling ts, so the
    // raiser stays clean.
    {
        var f = try Fixture.init(alloc);
        defer f.deinit();
        const raiser = mintId();
        try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
        try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
        const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
        try f.run(&.{ "rule", &d.text, "RULED: x." });
        tick(&f);
        try f.run(&.{ "edit", &raiser.text, "--append-body", "RECONCILED" });
        tick(&f);
        try f.run(&.{ "edit", &d.text, "--add-tag", "later" });
        try f.run(&.{"stale-rulings"});
        try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
        try f.run(&.{"compact"});
        try f.run(&.{"stale-rulings"});
        try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
    }

    // Arm 4 (only the exact body ts gets this right): rule, then a NON-body
    // edit to the raiser (a tag), compact. The watermark moves past the
    // ruling, but the body was never reconciled, so it must stay flagged.
    {
        var f = try Fixture.init(alloc);
        defer f.deinit();
        const raiser = mintId();
        try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
        try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
        const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
        try f.run(&.{ "rule", &d.text, "RULED: x." });
        tick(&f);
        try f.run(&.{ "edit", &raiser.text, "--add-tag", "later" });
        try f.run(&.{"compact"});
        const e = f.runExpectErr(&.{"stale-rulings"});
        try testing.expectEqual(@as(anyerror, error.StaleRulings), e);
        try testing.expect(std.mem.find(u8, f.out.items, "carrier") != null);
    }

    // Arm 5: rule, reconcile the body, THEN a non-body edit, compact -> clean.
    {
        var f = try Fixture.init(alloc);
        defer f.deinit();
        const raiser = mintId();
        try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
        try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
        const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
        try f.run(&.{ "rule", &d.text, "RULED: x." });
        tick(&f);
        try f.run(&.{ "edit", &raiser.text, "--append-body", "RECONCILED" });
        tick(&f);
        try f.run(&.{ "edit", &raiser.text, "--add-tag", "later" });
        try f.run(&.{"compact"});
        try f.run(&.{"stale-rulings"});
        try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
    }

    // Arm 6: a raiser with NO body is never reconciled by a non-body edit; the
    // snapshot add of a bodyless task carries no body_ts, which must still
    // mean "exactly 0", not "unknown, fall back to the watermark".
    {
        var f = try Fixture.init(alloc);
        defer f.deinit();
        const raiser = mintId();
        try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier" } });
        try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
        const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
        try f.run(&.{ "rule", &d.text, "RULED: x." });
        tick(&f);
        try f.run(&.{ "edit", &raiser.text, "--add-tag", "later" });
        const e1 = f.runExpectErr(&.{"stale-rulings"});
        try testing.expectEqual(@as(anyerror, error.StaleRulings), e1);
        try f.run(&.{"compact"});
        const e2 = f.runExpectErr(&.{"stale-rulings"});
        try testing.expectEqual(@as(anyerror, error.StaleRulings), e2);
        try testing.expect(std.mem.find(u8, f.out.items, "carrier") != null);
    }
}

test "trk stale-rulings: a re-ruled decision reports the same (newest) ruling ts before and after a compact" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const raiser = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
    try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    tick(&f);
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });
    tick(&f);
    try f.store.append(.{ .setState = .{ .id = d, .state = .open } });
    tick(&f);
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });

    try testing.expectEqual(@as(anyerror, error.StaleRulings), f.runExpectErr(&.{ "stale-rulings", "--json" }));
    const before = try testing.allocator.dupe(u8, f.out.items);
    defer testing.allocator.free(before);
    try f.run(&.{"compact"});
    try testing.expectEqual(@as(anyerror, error.StaleRulings), f.runExpectErr(&.{ "stale-rulings", "--json" }));
    try testing.expectEqualStrings(before, f.out.items);
}

test "trk stale-rulings: a snapshot written before body_ts (no key on the add) still loads and falls back to the watermark" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const raiser = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "carrier", .body = "orig" } });
    try f.run(&.{ "decision", "a fork", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.run(&.{ "rule", &d.text, "RULED: x." });
    tick(&f);
    try f.run(&.{ "edit", &raiser.text, "--add-tag", "later" });
    try f.run(&.{"compact"});

    // Strip every `,"body_ts":N` pair: the snapshot an older binary wrote.
    var sub = try f.tmp.dir.openDir(testing.io, ".tracker", .{});
    defer sub.close(testing.io);
    const snap = try sub.readFileAlloc(testing.io, "snapshot.jsonl", alloc, .unlimited);
    defer alloc.free(snap);
    try testing.expect(std.mem.find(u8, snap, "\"body_ts\":") != null);
    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(alloc);
    var rest: []const u8 = snap;
    while (std.mem.find(u8, rest, ",\"body_ts\":")) |i| {
        try stripped.appendSlice(alloc, rest[0..i]);
        var j = i + 1;
        while (rest[j] != ',' and rest[j] != '}') j += 1;
        rest = rest[j..];
    }
    try stripped.appendSlice(alloc, rest);
    try testing.expect(std.mem.find(u8, stripped.items, "body_ts") == null);
    try sub.writeFile(testing.io, .{ .sub_path = "snapshot.jsonl", .data = stripped.items });
    try f.reopen();

    // Fallback is the documented lower bound: the tag edit's watermark reads
    // as a body touch, so this old-snapshot case is a missed flag, not a crash.
    try f.run(&.{"stale-rulings"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
}

// ----------------------------------------------------------- helpers

// --------------------------------------------- body edits name their direction (01M0QJ8K4)

test "edit --body is REMOVED: a hard error naming both replacements, body untouched" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t", .body = "precious" } });

    // Removal, not deprecation: honoring it with a warning would still destroy
    // the body while the warning scrolls past in an agent's tool output.
    const e = f.runExpectErr(&.{ "edit", &t.text, "--body", "clobber" });
    try testing.expectEqual(@as(anyerror, error.UnknownFlag), e);
    try testing.expect(std.mem.find(u8, f.out.items, "--replace-body") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "--append-body") != null);
    try testing.expectEqualStrings("precious", f.store.get(t).?.body);
}

test "edit --append-body: appends after a blank line, and never separates from an empty body" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const empty = mintId();
    try f.store.append(.{ .add = .{ .id = empty, .title = "e", .body = "" } });
    try f.run(&.{ "edit", &empty.text, "--append-body", "first note" });
    // No leading separator when there was nothing to separate from.
    try testing.expectEqualStrings("first note", f.store.get(empty).?.body);

    // Second append gets exactly one blank line between entries.
    try f.run(&.{ "edit", &empty.text, "--append-body", "second note" });
    try testing.expectEqualStrings("first note\n\nsecond note", f.store.get(empty).?.body);

    // Trailing newlines on the existing body are normalized to exactly one
    // blank line, not stacked on top of the separator.
    const messy = mintId();
    try f.store.append(.{ .add = .{ .id = messy, .title = "m", .body = "line\n\n\n" } });
    try f.run(&.{ "edit", &messy.text, "--append-body", "added" });
    try testing.expectEqualStrings("line\n\nadded", f.store.get(messy).?.body);
}

test "edit --append-body from two worktrees on one base: the union merge keeps BOTH appends (01M32AHNQ)" {
    const alloc = testing.allocator;
    var lane_a = try Fixture.init(alloc);
    defer lane_a.deinit();
    var lane_b = try Fixture.init(alloc);
    defer lane_b.deinit();
    var main = try Fixture.init(alloc);
    defer main.deinit();

    // The shared base both lanes fork from.
    const t = mintId();
    try lane_a.store.append(.{ .add = .{ .id = t, .title = "t", .body = "original filing" } });
    const base = try lane_a.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(base);
    try lane_b.tmp.dir.createDirPath(io, ".tracker");
    try lane_b.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/log.jsonl", .data = base });
    try lane_b.reopen();

    // Each lane appends from its own frozen fold of that base.
    try lane_a.run(&.{ "edit", &t.text, "--append-body", "lane A: sub-task WAS built" });
    try lane_b.run(&.{ "edit", &t.text, "--append-body", "lane B: witness still owed" });

    // `merge=union` of the two logs: base once, then each side's new lines —
    // lane B's region first, the order that made lane A's text vanish.
    const log_a = try lane_a.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(log_a);
    const log_b = try lane_b.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(log_b);
    const merged = try std.mem.concat(alloc, u8, &.{ base, log_b[base.len..], log_a[base.len..] });
    defer alloc.free(merged);
    try main.tmp.dir.createDirPath(io, ".tracker");
    try main.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/log.jsonl", .data = merged });
    try main.reopen();

    const body = main.store.get(t).?.body;
    try testing.expect(std.mem.startsWith(u8, body, "original filing\n\n"));
    try testing.expect(std.mem.find(u8, body, "lane A: sub-task WAS built") != null);
    try testing.expect(std.mem.find(u8, body, "lane B: witness still owed") != null);
}

test "lost-appends: names every append a whole-body write discarded, with its text (01M32AHNQ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The measured history, as the pre-fix `--append-body` wrote it: whole
    // bodies. Lane A appended to the filing; lane B appended to the same
    // filing (A's text gone); lane C appended to A's body (B's text gone).
    const t = mintId();
    const base = "original filing";
    const a_body = base ++ "\n\nA: sub-task WAS built";
    try f.store.append(.{ .add = .{ .id = t, .title = "clobbered", .body = base } });
    try f.store.append(.{ .setBody = .{ .id = t, .body = a_body } });
    try f.store.append(.{ .setBody = .{ .id = t, .body = base ++ "\n\nB: witness owed" } });
    try f.store.append(.{ .setBody = .{ .id = t, .body = a_body ++ "\n\nC: re-verified" } });

    // NEGATIVES that must stay silent: ordinary appends, a --replace-body
    // unrelated to any earlier body, and appends onto an EMPTY body.
    const quiet = mintId();
    try f.store.append(.{ .add = .{ .id = quiet, .title = "quiet", .body = "x" } });
    try f.store.append(.{ .setBody = .{ .id = quiet, .body = "x\n\ny" } });
    try f.store.append(.{ .setBody = .{ .id = quiet, .body = "rewritten from scratch" } });
    try f.store.append(.{ .appendBody = .{ .id = quiet, .text = "delta" } });
    const empty = mintId();
    try f.store.append(.{ .add = .{ .id = empty, .title = "empty" } });
    try f.store.append(.{ .setBody = .{ .id = empty, .body = "p" } });
    try f.store.append(.{ .setBody = .{ .id = empty, .body = "q" } });

    try testing.expectEqual(@as(anyerror, error.LostAppends), f.runExpectErr(&.{"lost-appends"}));
    // Only B's text is lost TODAY: C's write carried A's back.
    try testing.expect(std.mem.find(u8, f.out.items, "1 append(s)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "| B: witness owed") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "A: sub-task") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "quiet") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "empty") == null);

    try testing.expectEqual(@as(anyerror, error.LostAppends), f.runExpectErr(&.{ "lost-appends", "--json" }));
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        const rows = parsed.value.array.items;
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqualStrings(&t.text, rows[0].object.get("id").?.string);
        try testing.expectEqualStrings("B: witness owed", rows[0].object.get("text").?.string);
        // Replay order is (ts, file order), so the lost write never follows its clobber. Not strictly before:
        // per-key `stampTs` is max(now, key newest), and two appends in one millisecond share a ts.
        try testing.expect(rows[0].object.get("lost_ts").?.integer <= rows[0].object.get("clobber_ts").?.integer);
    }

    // Putting the text back is the remedy, and clears the report.
    try f.run(&.{ "edit", &t.text, "--append-body", "B: witness owed" });
    try f.run(&.{"lost-appends"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
}

test "edit --append-body reads a body that lives ONLY in the snapshot (the truncation this verb exists to stop)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t", .body = "original diagnosis" } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .open } });

    // Compact moves the body into snapshot.jsonl and TRUNCATES the log. An
    // external helper scanning only log.jsonl for the last setBody now sees
    // NOTHING and reports "0 existing chars" — which is exactly how a
    // hand-built read-modify-write destroyed two real task bodies.
    try f.run(&.{"compact"});
    const log = try f.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(log);
    try testing.expect(std.mem.find(u8, log, "original diagnosis") == null);

    // trk reads its own fold, so the append keeps the pre-compact text.
    try f.run(&.{ "edit", &t.text, "--append-body", "2026-08-23: reproduced" });
    try testing.expectEqualStrings(
        "original diagnosis\n\n2026-08-23: reproduced",
        f.store.get(t).?.body,
    );

    // And it survives an on-disk reopen, so the merged text is what was written.
    var reopened = Store.open(alloc, io, f.tmp.dir);
    defer reopened.deinit();
    try reopened.load();
    try testing.expectEqualStrings(
        "original diagnosis\n\n2026-08-23: reproduced",
        reopened.get(t).?.body,
    );
}

test "edit --replace-body warns on a byte-identical write; --append-body never does" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t", .body = "same text" } });

    // The 2026-08-21 case: the write "succeeds" and adds nothing, and the
    // silence is what let the task be re-worked twice.
    try f.run(&.{ "edit", &t.text, "--replace-body", "same text" });
    try testing.expect(std.mem.find(u8, f.warn.items, "BYTE-IDENTICAL") != null);

    // A genuine change is silent.
    try f.run(&.{ "edit", &t.text, "--replace-body", "different text" });
    try testing.expect(std.mem.find(u8, f.warn.items, "BYTE-IDENTICAL") == null);

    // Scoped to --replace-body ONLY: an append that produces no change is a
    // different and far less interesting event, so warning there is noise.
    try f.run(&.{ "edit", &t.text, "--append-body", "" });
    try testing.expect(std.mem.find(u8, f.warn.items, "BYTE-IDENTICAL") == null);
}

test "edit: --replace-body and --append-body together is a usage error" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t", .body = "orig" } });

    const e = f.runExpectErr(&.{ "edit", &t.text, "--replace-body", "a", "--append-body", "b" });
    try testing.expectEqual(@as(anyerror, error.UsageError), e);
    try testing.expectEqualStrings("orig", f.store.get(t).?.body);
}

// --------------------------------------------- --rm-doc, the missing inverse (01M0QK1C4)

test "edit --rm-doc: removes a doc-ref, clears every section ref, and says so when absent" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t" } });

    // The originating symptom: a typo'd doc id was permanent short of hand
    // editing .tracker/, which every consuming runbook forbids.
    try f.run(&.{ "edit", &t.text, "--add-doc", "design", "--add-doc", "none" });
    try testing.expectEqual(@as(usize, 2), f.store.get(t).?.docrefs.items.len);

    try f.run(&.{ "edit", &t.text, "--rm-doc", "none" });
    try testing.expect(std.mem.find(u8, f.out.items, "-doc none") != null);
    const refs = f.store.get(t).?.docrefs.items;
    try testing.expectEqual(@as(usize, 1), refs.len);
    try testing.expectEqualStrings("design", refs[0].doc_id);

    // Idempotent like --rm-tag, but never silently reports a removal that did
    // not happen — a silent success on a typo reads as "removed" when nothing was.
    try f.run(&.{ "edit", &t.text, "--rm-doc", "none" });
    try testing.expect(std.mem.find(u8, f.out.items, "no such ref") != null);

    // One --rm-doc clears every section ref to that doc; a `#section` suffix on
    // the flag is accepted and ignored, so it round-trips an --add-doc value.
    try f.run(&.{ "edit", &t.text, "--add-doc", "spec#one", "--add-doc", "spec#two" });
    try testing.expectEqual(@as(usize, 3), f.store.get(t).?.docrefs.items.len);
    try f.run(&.{ "edit", &t.text, "--rm-doc", "spec#one" });
    const left = f.store.get(t).?.docrefs.items;
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqualStrings("design", left[0].doc_id);
}

test "rule: SABOTAGE PAIR -- records the ruling and CLOSES a decision; refuses (untouched) on a non-decision (01M2VFV83)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // POSITIVE half: a genuinely pending fork, with work waiting on it.
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "the display fix" } });
    const pending = mintId();
    try f.store.append(.{ .add = .{ .id = pending, .title = "fork", .body = "(a) or (b)?" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = pending, .declared = true } });
    try f.store.append(.{ .tag = .{ .id = pending, .tag = "net" } });
    try f.store.append(.{ .dep = .{ .from = work, .to = pending } });

    try f.run(&.{ "rule", &pending.text, "RULED: (a), see design.md" });
    const p = f.store.get(pending).?;
    try testing.expectEqualStrings("(a) or (b)?\n\nRULED: (a), see design.md", p.body);
    // CLOSING is the point: `done` satisfies a prereq, so the work waiting on
    // this fork is released by the ruling itself, with no second command.
    try testing.expectEqual(tracker.State.done, p.state);
    try testing.expect(p.state.satisfiesPrereq());
    try testing.expect(f.store.get(work).?.state == .open);
    // And it says what it released, so nobody has to go looking.
    try testing.expect(std.mem.find(u8, f.out.items, "unblocks 1 task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "the display fix") != null);
    // The released work is now what `next` hands out.
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "the display fix") != null);

    // DECLARATION IS NATURE: ruling must never clear it. If it did, the
    // answered question would become an ordinary open task and `next` would
    // hand it out as work to go build.
    try testing.expect(f.store.isDecision(pending));
    // Unrelated tags survive untouched.
    var kept_net = false;
    for (p.tags.items) |tg| {
        if (std.mem.eql(u8, tg, "net")) kept_net = true;
    }
    try testing.expect(kept_net);

    // PAIRED NEGATIVE half: ordinary work is refused outright, body untouched.
    // `rule` closes its target, so using it on a non-decision would close real
    // work on the strength of a note.
    const ordinary = mintId();
    try f.store.append(.{ .add = .{ .id = ordinary, .title = "unrelated", .body = "security note" } });

    const e = f.runExpectErr(&.{ "rule", &ordinary.text, "RULED: nope" });
    try testing.expectEqual(@as(anyerror, error.UsageError), e);
    const u = f.store.get(ordinary).?;
    try testing.expectEqualStrings("security note", u.body);
    try testing.expectEqual(tracker.State.open, u.state);
    try testing.expect(std.mem.find(u8, f.out.items, "is not a decision") != null);

    // An ALREADY-ruled decision is refused too, rather than appended to
    // silently -- a second ruling on a settled fork is a mistake, not an edit.
    const e2 = f.runExpectErr(&.{ "rule", &pending.text, "RULED: actually (b)" });
    try testing.expectEqual(@as(anyerror, error.UsageError), e2);
    try testing.expectEqualStrings("(a) or (b)?\n\nRULED: (a), see design.md", f.store.get(pending).?.body);

    // A SECOND decision is untouched by ruling the first.
    const other = mintId();
    try f.store.append(.{ .add = .{ .id = other, .title = "other fork" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = other, .declared = true } });
    try testing.expectEqual(tracker.State.open, f.store.get(other).?.state);
}

test "rule: too few or too many positional args is a usage error, task untouched" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t", .body = "orig" } });
    try f.store.append(.{ .tag = .{ .id = t, .tag = "scott-decision" } });

    try testing.expectEqual(@as(anyerror, error.MissingArgument), f.runExpectErr(&.{"rule"}));
    try testing.expectEqual(@as(anyerror, error.MissingArgument), f.runExpectErr(&.{ "rule", &t.text }));
    try testing.expectEqual(
        @as(anyerror, error.UsageError),
        f.runExpectErr(&.{ "rule", &t.text, "RULED: a", "extra" }),
    );
    try testing.expectEqualStrings("orig", f.store.get(t).?.body);
    try testing.expectEqual(@as(usize, 1), f.store.get(t).?.tags.items.len);
}

test "a VALID flag placed before the positional is told the id comes first, not 'did you mean' itself" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "B" } });

    const cases = [_]struct { args: []const []const u8, flag: []const u8, verb: []const u8, slots: []const u8 }{
        .{ .args = &.{ "arc", "--standing", &a.text }, .flag = "--standing", .verb = "arc", .slots = "<id>" },
        .{ .args = &.{ "in", &a.text, "--seq", "3", &b.text }, .flag = "--seq", .verb = "in", .slots = "<task> <arc>" },
        .{ .args = &.{ "edit", "--title", "x", &a.text }, .flag = "--title", .verb = "edit", .slots = "<id>" },
    };
    for (cases) |c| {
        try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(c.args));
        try testing.expect(std.mem.find(u8, f.out.items, "did you mean") == null);
        var want: [96]u8 = undefined;
        const w = try std.fmt.bufPrint(&want, "'{s}' is a flag of this verb; the {s} comes first: trk {s} {s} {s}", .{ c.flag, c.slots, c.verb, c.slots, c.flag });
        try testing.expect(std.mem.find(u8, f.out.items, w) != null);
    }
}

test "rule: a misspelled flag is an unknown flag naming --stamp, never the ruling text; the decision stays open" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "decision", "which way" });
    const d = f.store.allIds(alloc) catch unreachable;
    defer alloc.free(d);
    const id = d[0];
    const log_before = try support.logLen(f.tmp.dir);

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "rule", &id.text, "--stmap" }));
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean '--stamp'") != null);
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "rule", "--stmap", &id.text }));
    try testing.expect(f.store.get(id).?.state != .done);
    try testing.expectEqual(log_before, try support.logLen(f.tmp.dir));
}

test "rule: `-` reads the ruling from stdin, same as --append-body" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t" } });
    try f.store.append(.{ .decisionDeclare = .{ .id = t, .declared = true } });

    try f.tmp.dir.writeFile(io, .{ .sub_path = "ruling.txt", .data = "RULED: piped\n" });
    const stdin_file = try f.tmp.dir.openFile(io, "ruling.txt", .{});
    defer stdin_file.close(io);
    f.c.stdin = stdin_file;

    try f.run(&.{ "rule", &t.text, "-" });
    try testing.expectEqualStrings("RULED: piped", f.store.get(t).?.body);
    try testing.expectEqual(tracker.State.done, f.store.get(t).?.state);
}

// DELETED with the tag-based `rule` (01M2VFV83) and the `rule.tag` config key
// itself (01M2VFX25): `rule` no longer looks for or removes any tag, so there is
// nothing for the knob to override. The legacy tag a repo used is now an
// argument to `trk migrate-decisions --from-tag`, so trk ships no name for it
// and stores none.

test "undocref survives a reopen and a compact (it is a real event, not a display filter)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "t" } });
    try f.run(&.{ "edit", &t.text, "--add-doc", "bad" });
    try f.run(&.{ "edit", &t.text, "--rm-doc", "bad" });

    {
        var reopened = Store.open(alloc, io, f.tmp.dir);
        defer reopened.deinit();
        try reopened.load();
        try testing.expectEqual(@as(usize, 0), reopened.get(t).?.docrefs.items.len);
    }

    // compact GCs the removal for free: serializeState simply never emits a ref
    // that is no longer there, so the tombstone costs nothing long-term.
    try f.run(&.{"compact"});
    var after = Store.open(alloc, io, f.tmp.dir);
    defer after.deinit();
    try after.load();
    try testing.expectEqual(@as(usize, 0), after.get(t).?.docrefs.items.len);
    const snap = try f.tmp.dir.readFileAlloc(io, ".tracker/snapshot.jsonl", alloc, .unlimited);
    defer alloc.free(snap);
    try testing.expect(std.mem.find(u8, snap, "undocref") == null);
}

// --------------------------------------------- dep/undep name the direction (01M0QKHWQ)

test "dep/undep: the bare two-positional form is a hard error naming the fix" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "B" } });

    // Tolerating the legacy spelling would keep the exact footgun: two bare
    // positionals of the same type, whose swap wires a VALID backwards edge.
    const e = f.runExpectErr(&.{ "dep", &a.text, &b.text });
    try testing.expectEqual(@as(anyerror, error.UsageError), e);
    try testing.expect(std.mem.find(u8, f.out.items, "--needs") != null);
    try testing.expectEqual(@as(usize, 0), f.store.needs.items.len);

    const e2 = f.runExpectErr(&.{ "undep", &a.text, &b.text });
    try testing.expectEqual(@as(anyerror, error.UsageError), e2);

    // A lone positional is a usage error too, not a silent no-op.
    const e3 = f.runExpectErr(&.{ "dep", &a.text });
    try testing.expectEqual(@as(anyerror, error.MissingArgument), e3);
}

test "dep <id> --needs <id>: wires the edge, repeats, and undep undoes it in the same shape" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const needer = mintId();
    const p1 = mintId();
    const p2 = mintId();
    for ([_]Ulid{ needer, p1, p2 }) |id|
        try f.store.append(.{ .add = .{ .id = id, .title = "t" } });

    // Repeats allowed for the same reason `trk add --needs` allows them.
    try f.run(&.{ "dep", &needer.text, "--needs", &p1.text, "--needs", &p2.text });
    try testing.expectEqual(@as(usize, 2), f.store.needs.items.len);
    for (f.store.needs.items) |e| try testing.expect(e.from.eql(needer));

    // Same sentence, one verb changed.
    try f.run(&.{ "undep", &needer.text, "--needs", &p1.text });
    try testing.expectEqual(@as(usize, 1), f.store.needs.items.len);
    try testing.expect(f.store.needs.items[0].to.eql(p2));
}

// DELETED: archive's decision guard (01M2VFX25). The guard, its two override
// flags, the hit-set digest protocol and every arm asserting them are gone with
// the mechanism they protected — a fork is now its own node, so archiving the
// task that raised it cannot bury it, and there is nothing left for a body scan
// to defend. What the scan could still find (prose written before decisions
// existed) moved to `trk migrate-decisions` as a one-shot finder, and is tested
// there. The id-shape refusal below SURVIVES: its original occasion was a second
// id typed after --allow-buried-decisions-for, but `archive`'s positional is a
// SEARCH TERM, so a bare id there still matches nothing and reports an empty run.

// -------------------------- 01M13JXWS: the id-shape refusal must not eat English

test "archive: 9+ letter English words are search terms, not ids -- the id refusal only fires on a digit-leading token" {
    // Crockford base32 excludes only I/L/O/U, so ordinary English words of 9+
    // letters all satisfy the alphabet test. Before the leading-digit gate,
    // every word below hard-errored with "looks like a task id, not a search
    // word" on archive's ONLY search surface.
    const words = [_][]const u8{
        "statement", "namespace",  "webserver",  "watermark",
        "regressed", "parameters", "assessment", "management",
    };
    for (words) |w| {
        const alloc = testing.allocator;
        var f = try Fixture.init(alloc);
        defer f.deinit();

        const a = mintId();
        try f.store.append(.{ .add = .{ .id = a, .title = "unrelated", .body = "plain" } });
        try f.store.append(.{ .setState = .{ .id = a, .state = .done } });

        // `try` IS the assertion: a UsageError here is the bug.
        try f.run(&.{ "archive", w });
        // ...and it was taken as a SEARCH term, not ignored: nothing matched,
        // so the done task is untouched.
        try testing.expect(std.mem.find(u8, f.out.items, "(no done tasks to archive)") != null);
        try testing.expectEqual(tracker.State.done, f.store.get(a).?.state);
    }
}

test "archive: an id-shaped English word still FILTERS, while a real task id in the same slot is still a hard error" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const hit = mintId();
    try f.store.append(.{ .add = .{ .id = hit, .title = "namespace collision in the render projection", .body = "done" } });
    const miss = mintId();
    try f.store.append(.{ .add = .{ .id = miss, .title = "unrelated", .body = "done" } });
    try f.store.append(.{ .setState = .{ .id = hit, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = miss, .state = .done } });

    var sb: [ulid.len]u8 = undefined;
    const miss_s = try f.c.shortId(miss, &sb);

    // EXCLUDES correctly: a digit-leading id in the positional slot is still
    // refused outright -- the finding-7 guarantee is not weakened by the gate.
    {
        const e = f.runExpectErr(&.{ "archive", miss_s });
        try testing.expectEqual(@as(anyerror, error.UsageError), e);
        try testing.expectEqual(tracker.State.done, f.store.get(hit).?.state);
        try testing.expectEqual(tracker.State.done, f.store.get(miss).?.state);
    }
    // INCLUDES correctly: the word narrows the run to the one task it matches.
    {
        try f.run(&.{ "archive", "namespace" });
        try testing.expectEqual(tracker.State.archived, f.store.get(hit).?.state);
        try testing.expectEqual(tracker.State.done, f.store.get(miss).?.state);
    }
}

// ----------------------------------------------------------- compacted-id resolution (01M2M2K1J)
//
// The defect these close: `compact` is the only thing that destroys an id, and
// afterwards `trk show` answered "no task matches" — the SAME words it gives an
// id that never existed. Every arm below is therefore PAIRED: whatever proves a
// compacted id now resolves sits beside a proof that a genuinely unknown id
// still does not, or the "fix" is just a lookup that says yes to everything.

/// A full-length, well-formed ULID that no fixture ever mints: all-Z after the
/// leading `01`, so it cannot collide with `mintId`'s stream. The NEGATIVE half
/// of every arm below — the id that must keep reporting missing.
const never_id = "01ZZZZZZZZZZZZZZZZZZZZZZZZ";

test "show: a COMPACTED id resolves as COMPACTED — a live one stays live and an unknown one stays missing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const live = mintId();
    // Minted far from the others in TIME on purpose: a ULID's first 10
    // characters are its millisecond stamp, so two ids minted a millisecond
    // apart share a 9-char prefix. A short prefix of a task minted next to the
    // live ones would be ambiguous against the LIVE set and never reach the
    // tombstone lookup at all — the arm would pass for the wrong reason.
    const gone = ulid.mintAt(io, 5_000_001);
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc root" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated work", .short = gone.text[0..9] } });
    try f.store.append(.{ .in = .{ .task = gone, .arc = arc } });
    try f.store.append(.{ .add = .{ .id = live, .title = "still open" } });
    // `archived` is what `trk archive` leaves behind, and what compact collects.
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });

    try f.run(&.{"compact"});
    try testing.expect(std.mem.find(u8, f.out.items, "entombed") != null);
    try f.reopen();

    // The task really is GONE from the live store — otherwise the arm below
    // would be resolving a live task and proving nothing.
    try testing.expect(f.store.get(gone) == null);

    // POSITIVE: the compacted id resolves, by its frozen SHORT id (the shape
    // citations actually use), and says COMPACTED.
    const short = gone.text[0..9];
    const e = f.runExpectErr(&.{ "show", short });
    try testing.expectEqual(@as(anyerror, error.CompactedId), e);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "graduated work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "archived") != null);
    // The arc it belonged to is on the record — the membership edge compact
    // deleted along with the task.
    try testing.expect(std.mem.find(u8, f.out.items, &arc.text) != null);
    // And it must not read as a live task at a glance.
    try testing.expect(std.mem.find(u8, f.out.items, "prereqs (needs)") == null);

    // Same answer by full id and by a bare prefix of it.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text }));
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", gone.text[0..12] }));

    // NEGATIVE 1: an id that was never real is STILL missing. Without this the
    // arm above would pass just as well on a lookup that says yes to anything.
    const miss = f.runExpectErr(&.{ "show", never_id });
    try testing.expectEqual(@as(anyerror, error.NoSuchId), miss);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") == null);

    // NEGATIVE 2: a LIVE task is untouched — no tombstone, no COMPACTED banner.
    try f.run(&.{ "show", &live.text });
    try testing.expect(std.mem.find(u8, f.out.items, "still open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "prereqs (needs)") != null);
}

test "compact entombs ONLY what it collects — a live task never gets a tombstone" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const live = mintId();
    const archived = mintId();
    const dropped = mintId();
    const ghost = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "live" } });
    try f.store.append(.{ .add = .{ .id = archived, .title = "archived one" } });
    try f.store.append(.{ .add = .{ .id = dropped, .title = "dropped one" } });
    try f.store.append(.{ .setState = .{ .id = archived, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = dropped, .state = .dropped } });
    // An id with events but no `add` anywhere: a ghost, the third collectable
    // class. Its `open` state is a default, not a judgment — so the record must
    // say "ghost", never "open".
    try f.store.append(.{ .setBody = .{ .id = ghost, .body = "orphan" } });

    try f.run(&.{"compact"});
    try f.reopen();

    try testing.expectEqual(@as(usize, 3), f.store.tombstones.items.len);
    // The one that matters: the LIVE task must not be in the index. A tombstone
    // for a live id would make `show` report a live task as gone — the same
    // class of wrong verdict, pointing the other way.
    try testing.expect(f.store.lookupTombstone(&live.text) == .none);

    switch (f.store.lookupTombstone(&archived.text)) {
        .one => |tb| try testing.expectEqualStrings("archived", tb.reason.token()),
        else => return error.TestExpectedTombstone,
    }
    switch (f.store.lookupTombstone(&dropped.text)) {
        .one => |tb| try testing.expectEqualStrings("dropped", tb.reason.token()),
        else => return error.TestExpectedTombstone,
    }
    switch (f.store.lookupTombstone(&ghost.text)) {
        .one => |tb| try testing.expectEqualStrings("ghost", tb.reason.token()),
        else => return error.TestExpectedTombstone,
    }
    try testing.expect(f.store.lookupTombstone(never_id) == .none);

    // The listing verb reports the same three, and only those.
    try f.run(&.{"tombstones"});
    try testing.expect(std.mem.find(u8, f.out.items, "3 compacted task(s)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, &live.text) == null);
}

test "show --json/--body on a compacted id: a machine-readable flag, and the stored body on stdout" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated", .body = "a real body" } });
    try f.store.append(.{ .add = .{ .id = live, .title = "kept", .body = "live body" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();

    // POSITIVE: --json carries a key the live view never emits.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "\"compacted\":true") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "graduated") != null);
    // NEGATIVE: a live task's --json must NOT carry it, or the flag is noise.
    try f.run(&.{ "show", &live.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted") == null);

    // POSITIVE: `--json` carries the stored body; `--body` prints exactly it
    // (the read half of a pipe), still exit 2.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "\"body\":\"a real body\"") != null);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--body" }));
    try testing.expectEqualStrings("a real body\n", f.out.items);
    // NEGATIVE: a live task's --body still emits its bytes, on stdout.
    try f.run(&.{ "show", &live.text, "--body" });
    try testing.expectEqualStrings("live body\n", f.out.items);
}

test "show: a prefix matching two COMPACTED ids is ambiguous, not silently one of them" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Two ids one millisecond apart share their first 9 timestamp characters.
    const a = ulid.mintAt(io, 3_000_001);
    const b = ulid.mintAt(io, 3_000_002);
    try f.store.append(.{ .add = .{ .id = a, .title = "first gone" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "second gone" } });
    try f.store.append(.{ .setState = .{ .id = a, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = b, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();

    const shared = a.text[0..9];
    try testing.expectEqualStrings(shared, b.text[0..9]); // the premise, asserted
    const e = f.runExpectErr(&.{ "show", shared });
    try testing.expectEqual(@as(anyerror, error.AmbiguousId), e);
    try testing.expect(std.mem.find(u8, f.out.items, "first gone") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "second gone") != null);

    // The unambiguous halves still resolve to the right record.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &a.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "first gone") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "second gone") == null);
}

test "tombstones --rebuild: recovers an id compacted BEFORE the index existed, and only a real one" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "pre-index work", .short = gone.text[0..9] } });
    try f.store.append(.{ .add = .{ .id = live, .title = "kept" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });

    // A real repo at the store root, with the log COMMITTED — the only place a
    // compacted id survives once the working tree no longer has it.
    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "tracker log before the compact");

    try f.run(&.{"compact"});
    try f.reopen();

    // Simulate the PRE-INDEX era: the compact happened, but no tombstone was
    // ever written for it. That is the state every already-compacted id in a
    // real repo is in, and it is this test's own RED baseline — asserted, not
    // assumed, one line below.
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.reopen();
    try testing.expectEqual(@as(usize, 0), f.store.tombstones.items.len);
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", &gone.text }));

    // The recovery.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 new tombstone(s) recorded") != null);

    // POSITIVE: the same citation that reported missing one call ago now
    // resolves, with the title recovered out of the history.
    const e = f.runExpectErr(&.{ "show", &gone.text });
    try testing.expectEqual(@as(anyerror, error.CompactedId), e);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "pre-index work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "git-history") != null);
    // The state at the end of its life, not the state it was born in.
    try testing.expect(std.mem.find(u8, f.out.items, "archived") != null);

    // NEGATIVE 1: a never-existed id is NOT recovered — a history scan that
    // resolved anything id-shaped would be worse than no scan at all.
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", never_id }));
    // NEGATIVE 2: the LIVE task was in that same history and must NOT have been
    // entombed — a tombstone for it would make `show` call a live task gone.
    try testing.expectEqual(@as(usize, 1), f.store.tombstones.items.len);
    try testing.expect(f.store.lookupTombstone(&live.text) == .none);
    try f.run(&.{ "show", &live.text });
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") == null);

    // Idempotent: a second run records nothing new.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 new tombstone(s) recorded") != null);
}

test "tombstones --rebuild warns on an unpinned .gitattributes too (01M2N0QW2) — it can be the FIRST write to tombstones.jsonl, before any compact ever runs" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "pre-index work", .short = gone.text[0..9] } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "tracker log before the compact");

    try f.run(&.{"compact"});
    try f.reopen();
    // This store has never had a tombstones.jsonl at all — `--rebuild` below
    // is its first-ever write to that file, and there is deliberately NO
    // .tracker/.gitattributes on disk (the Fixture scaffolds the store
    // directly, without going through `init`).
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.reopen();
    try testing.expectEqual(@as(usize, 0), f.store.tombstones.items.len);

    f.warn.clearRetainingCapacity();
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 new tombstone(s) recorded") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, ".gitattributes is absent") != null);

    // Pin it, and the warning goes silent on the next rebuild — proves the
    // check is live (not a permanent nag) and that `--rebuild` itself is the
    // call site being exercised, not some other command run in between.
    try f.tmp.dir.writeFile(io, .{
        .sub_path = ".tracker/.gitattributes",
        .data = tracker.store.gitattributes_text,
        .flags = .{},
    });
    f.warn.clearRetainingCapacity();
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.warn.items, ".gitattributes") == null);
}

test "tombstones --rebuild: recovers a GHOST whose full committed history is setBody+dep only — no add/setTitle/setShort/setState anywhere (01M2N8WMD's exact shape)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // `gone` is NEVER `add`ed — only referenced by a `setBody` and a `dep`
    // edge to `live`. This is `compact`'s own "ghost" class (`!t.has_add`,
    // `isCollectable` unconditionally), and it is the real shape of
    // 01KVR2E1KTXC65HD5175N373AH's committed history, confirmed by a direct
    // `git log --all -p` read of the Enix tracker (01M2N8WMD): no naming
    // event ever landed for it, only a body and an edge.
    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "kept" } });
    try f.store.append(.{ .setBody = .{ .id = gone, .body = "ghost's only recoverable content" } });
    try f.store.append(.{ .dep = .{ .from = gone, .to = live } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "tracker log before the compact");

    // `compact` collects `gone` as a ghost (has_add=false) regardless of
    // state, and — under TODAY's code — would entomb it with reason "ghost"
    // (verified live by the sibling test above this one). We are about to
    // ERASE that entombment to simulate the pre-index era, so this run's own
    // "ghost" classification is not what --rebuild has to work with below.
    try f.run(&.{"compact"});
    try f.reopen();

    // Simulate the PRE-INDEX era, exactly as the sibling test above does:
    // the compact happened, but (as it would have before 01M2M2K1J) no
    // tombstone survives for it. RED baseline, asserted not assumed.
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.reopen();
    try testing.expectEqual(@as(usize, 0), f.store.tombstones.items.len);
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", &gone.text }));

    // The recovery: a ghost's committed history holds no add/setTitle/
    // setShort/setState event, so the narrow op-switch that predates this fix
    // would build no `recs` entry for it at all and `--rebuild` would report
    // it recovered nothing. With `model.eventTaskIds` seeding an entry from
    // the `setBody`/`dep` events themselves, it is found.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 new tombstone(s) recorded") != null);

    // POSITIVE: resolves as COMPACTED. Reason is "unknown", not "ghost" — the
    // git-history scan can only recover what a NAMING event says, and this
    // id's history holds none (its `--rebuild`-time original "ghost" verdict
    // from `compact` was the very tombstone line this test erased above to
    // simulate the pre-index era, so it is not available here either — the
    // real-world case, 01KVR2E1KTXC65HD5175N373AH, is in exactly this state
    // permanently, its `compact` having predated the index outright). Title
    // "(not recorded)" for the same reason: a `setBody` is not title-bearing.
    const e = f.runExpectErr(&.{ "show", &gone.text });
    try testing.expectEqual(@as(anyerror, error.CompactedId), e);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "unknown") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "(not recorded)") != null);

    // The live edge target is untouched.
    try testing.expectEqual(@as(usize, 1), f.store.tombstones.items.len);
    try testing.expect(f.store.lookupTombstone(&live.text) == .none);

    // Idempotent.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 new tombstone(s) recorded") != null);
}

test "tombstones --verify: FAILS naming the gap while the index is incomplete, PASSES once --rebuild closes it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "kept" } });
    try f.store.append(.{ .setBody = .{ .id = gone, .body = "ghost body" } });
    try f.store.append(.{ .dep = .{ .from = gone, .to = live } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "tracker log before the compact");

    try f.run(&.{"compact"});
    try f.reopen();
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.reopen();

    // POSITIVE (of the gap): the index is genuinely incomplete (the ghost is
    // gone from the live store and entombed nowhere) — `--verify` must FAIL
    // and name it, never report a bare "OK" over a gap it didn't look for.
    const e = f.runExpectErr(&.{ "tombstones", "--verify" });
    try testing.expectEqual(@as(anyerror, error.TombstoneIndexIncomplete), e);
    try testing.expect(std.mem.find(u8, f.out.items, "verify FAILED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, &gone.text) != null);
    try testing.expect(std.mem.find(u8, f.out.items, "unknown") != null);
    // NEGATIVE (paired): the LIVE edge target must never be reported as a
    // gap — it is still in the live store, so it is not what "neither live
    // nor entombed" means, and flagging it would be exactly the false
    // "dangling" verdict 01M2N6RQJ's incident was about, just moved to a new
    // command.
    try testing.expect(std.mem.find(u8, f.out.items, &live.text) == null);
    // It must NEVER write — a verify that also repairs stops being a check
    // that can fail.
    try testing.expectEqual(@as(usize, 0), f.store.tombstones.items.len);

    // POSITIVE: once `--rebuild` closes the gap, `--verify` passes clean.
    try f.run(&.{ "tombstones", "--rebuild" });
    try f.run(&.{ "tombstones", "--verify" });
    try testing.expect(std.mem.find(u8, f.out.items, "verify OK") != null);
}

test "tombstones: --verify takes no other flags; --json lists the index as an array" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "tombstones", "--verify", "--rebuild" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--verify takes no other flags") != null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "tombstones", "--verify", "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--verify takes no other flags") != null);

    // Empty index: an empty array. After a compact: one object per compacted task.
    try f.run(&.{ "tombstones", "--json" });
    try testing.expectEqualStrings("[]\n", f.out.items);
    const gone = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "compacted away" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .dropped } });
    try f.run(&.{"compact"});
    try f.reopen();
    try f.run(&.{ "tombstones", "--json" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.value.array.items.len);
    try testing.expectEqualStrings(&gone.text, p.value.array.items[0].object.get("id").?.string);
}

test "stale and tombstones --rebuild/--verify: a git history that cannot be read is GitLogFailed (exit 3), never a quiet empty answer" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "--version" }); // skips on a host with no git
    // A `.git` file naming a gitdir that does not exist: git refuses ("not a git
    // repository", exit 128) without walking up to whatever repo encloses the tmpDir.
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: ./no-such-gitdir\n" });

    try testing.expectEqual(@as(anyerror, error.GitLogFailed), f.runExpectErr(&.{"stale"}));
    try testing.expect(std.mem.find(u8, f.out.items, "'git log' failed") != null);
    try testing.expectEqual(@as(anyerror, error.GitLogFailed), f.runExpectErr(&.{ "tombstones", "--rebuild" }));
    try testing.expect(std.mem.find(u8, f.out.items, "'git log' failed") != null);
    try testing.expectEqual(@as(anyerror, error.GitLogFailed), f.runExpectErr(&.{ "tombstones", "--verify" }));
    try testing.expect(std.mem.find(u8, f.out.items, "'git log' failed") != null);
}

test "a REFUSED compact restores the tombstone index too — no tombstone for a task that is still live" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const keep = mintId();
    const gone = mintId();
    try f.store.append(.{ .add = .{ .id = keep, .title = "Keep", .body = "keep's real body" } });
    try f.store.append(.{ .add = .{ .id = gone, .title = "Gone" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });

    // Sabotage the round-trip self-verify: the compact is REFUSED and the
    // pre-compact files restored. The tombstone for `gone` was already written
    // by then (it is durable BEFORE the destructive rewrite), so if it is not
    // rolled back with the rest, the store is left claiming a task is compacted
    // while it is still live and still archivable.
    f.store.test_sabotage_body = .{ .id = keep, .replacement = "CORRUPTED" };
    try testing.expectEqual(@as(anyerror, error.CompactVerifyFailed), f.runExpectErr(&.{"compact"}));

    try f.reopen();
    try testing.expectEqual(@as(usize, 0), f.store.tombstones.items.len);
    try testing.expect(f.store.get(gone) != null); // still live, as the refusal promises
    // ...and `show` still answers as a LIVE task, not as a compacted one.
    try f.run(&.{ "show", &gone.text });
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") == null);

    // The POSITIVE half: with the sabotage cleared, the same compact DOES
    // entomb it — so the arm above measures the rollback, not a write path that
    // never fires in the first place.
    f.store.test_sabotage_body = null;
    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expectEqual(@as(usize, 1), f.store.tombstones.items.len);
    try testing.expect(f.store.lookupTombstone(&gone.text) == .one);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text }));
}

// --------------------------------------------- tree: graduated arc members
//
// 01M29P5T7. The measured incident: `trk tree <arc>` on an arc whose members
// had all been archived + compacted printed a well-formed one-line tree, which
// is exactly what a never-sliced arc prints — and a lane was dispatched to
// "design and slice" work that had already shipped. `show` on a collected id
// at least said something distinctive; `tree` said something NORMAL.
//
// Every test below is paired on purpose. Making absence speak is only a fix if
// PRESENCE still reads as presence: an arc with graduated members must show
// them, AND an arc that genuinely has none must still render as genuinely
// empty. A change satisfying only the first half would swap one
// indistinguishable pair for another, pointing the other way.

test "tree: an arc whose members were compacted reports them — one with none stays genuinely empty" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Built-and-graduated arc: one live member, two collected ones.
    const built = mintId();
    const still_open = mintId();
    const d1 = ulid.mintAt(io, 6_000_001);
    const d2 = ulid.mintAt(io, 6_500_001);
    // Never-sliced arc, and an arc with a live member only. Both are the
    // negative half: neither may grow a compacted-members block.
    const bare = mintId();
    const live_only = mintId();
    const live_member = mintId();

    try f.store.append(.{ .add = .{ .id = built, .title = "Arc: the reshape" } });
    try f.store.append(.{ .arcDeclare = .{ .id = built, .declared = true } });
    try f.store.append(.{ .add = .{ .id = still_open, .title = "the unfinished remainder" } });
    try f.store.append(.{ .in = .{ .task = still_open, .arc = built, .seq = 2 } });
    try f.store.append(.{ .add = .{ .id = d1, .title = "D1 the first slice", .short = d1.text[0..9] } });
    try f.store.append(.{ .in = .{ .task = d1, .arc = built, .seq = 0 } });
    try f.store.append(.{ .add = .{ .id = d2, .title = "D2 the second slice", .short = d2.text[0..9] } });
    try f.store.append(.{ .in = .{ .task = d2, .arc = built, .seq = 1 } });
    try f.store.append(.{ .setState = .{ .id = d1, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = d2, .state = .archived } });

    try f.store.append(.{ .add = .{ .id = bare, .title = "Arc: never sliced" } });
    try f.store.append(.{ .arcDeclare = .{ .id = bare, .declared = true } });
    try f.store.append(.{ .add = .{ .id = live_only, .title = "Arc: all live" } });
    try f.store.append(.{ .arcDeclare = .{ .id = live_only, .declared = true } });
    try f.store.append(.{ .add = .{ .id = live_member, .title = "a live slice" } });
    try f.store.append(.{ .in = .{ .task = live_member, .arc = live_only, .seq = 0 } });

    try f.run(&.{"compact"});
    try f.reopen();

    // The premise of the whole test: the members really are gone from the live
    // store AND their membership edges went with them. Without this the
    // positive arm below could be reading live `ins` rows and proving nothing.
    try testing.expect(f.store.get(d1) == null);
    try testing.expect(f.store.get(d2) == null);
    for (f.store.ins.items) |e| try testing.expect(!e.task.eql(d1) and !e.task.eql(d2));

    // POSITIVE: the built arc names its graduated members.
    try f.run(&.{ "tree", &built.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members (2)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "D1 the first slice") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "D2 the second slice") != null);
    // Live members are untouched — the block is an addition, not a replacement.
    try testing.expect(std.mem.find(u8, f.out.items, "the unfinished remainder") != null);

    // A graduated member must not be skimmable as a live one: its row carries
    // the `compacted:` prefix and no `[ ]`/`[x]`-style state marker. Checked by
    // building the exact row rather than by searching for the title alone,
    // which would pass on a row rendered like any other tree node.
    const row1 = try alloc.print("compacted: {s}  was archived  D1 the first slice", .{d1.text[0..9]});
    defer alloc.free(row1);
    try testing.expect(std.mem.find(u8, f.out.items, row1) != null);
    const row2 = try alloc.print("compacted: {s}  was archived  D2 the second slice", .{d2.text[0..9]});
    defer alloc.free(row2);
    try testing.expect(std.mem.find(u8, f.out.items, row2) != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, "compacted: "));

    // NEGATIVE 1: an arc that was genuinely never sliced still renders as a
    // bare one-line tree. This is the arm a block printed unconditionally (or a
    // membership filter matching too widely) fails.
    try f.run(&.{ "tree", &bare.text });
    try testing.expect(std.mem.find(u8, f.out.items, "Arc: never sliced") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "compacted: ") == null);

    // NEGATIVE 2: an arc with live members and no graduated ones likewise says
    // nothing about compaction — the block appears for the arc that HAS them,
    // not for every arc.
    try f.run(&.{ "tree", &live_only.text });
    try testing.expect(std.mem.find(u8, f.out.items, "a live slice") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members") == null);
}

test "tree: a COMPACTED root answers COMPACTED with its graduated members, not \"no task matches\"" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Minted far apart in time so a short prefix of one is not a prefix of
    // another (a ULID's first 10 chars are its ms stamp).
    const arc = ulid.mintAt(io, 7_000_001);
    const member = ulid.mintAt(io, 7_500_001);
    const live_arc = mintId();

    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc: finished and graduated", .short = arc.text[0..9] } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = member, .title = "its one slice", .short = member.text[0..9] } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .setState = .{ .id = member, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = arc, .state = .archived } });
    try f.store.append(.{ .add = .{ .id = live_arc, .title = "Arc: still here" } });
    try f.store.append(.{ .arcDeclare = .{ .id = live_arc, .declared = true } });

    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expect(f.store.get(arc) == null);

    // POSITIVE: the same three-way verdict `show` gives — exit 2, COMPACTED —
    // and the arc's graduated members under the record, so the reader learns
    // both that the arc was real and what was in it.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "tree", arc.text[0..9] }));
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Arc: finished and graduated") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members (1)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "its one slice") != null);

    // NEGATIVE 1: an id that never existed is still absent — error.NoSuchId,
    // no COMPACTED banner. Without this the arm above would pass on a lookup
    // that says yes to anything.
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "tree", never_id }));
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") == null);

    // NEGATIVE 2: a LIVE arc still renders as a live tree, exit 0.
    try f.run(&.{ "tree", &live_arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "Arc: still here") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") == null);
}

test "tree --json: compacted_members is always at the root, empty when there are none" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const live = mintId();
    const prereq = mintId();
    const gone = ulid.mintAt(io, 8_000_001);
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc J" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = live, .title = "live J" } });
    try f.store.append(.{ .in = .{ .task = live, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .add = .{ .id = prereq, .title = "prereq J" } });
    try f.store.append(.{ .dep = .{ .from = live, .to = prereq } });
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated J", .short = gone.text[0..9] } });
    try f.store.append(.{ .in = .{ .task = gone, .arc = arc, .seq = 0 } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });

    try f.run(&.{"compact"});
    try f.reopen();

    // POSITIVE: one entry, carrying the `"compacted":true` discriminator the
    // live node shape never emits, so a reader branches on a key rather than on
    // a missing one.
    try f.run(&.{ "tree", &arc.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"compacted_members\":[{\"compacted\":true") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"title\":\"graduated J\"") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"was\":\"archived\"") != null);
    // Root only: a child's `children` is its prereq list, never a place a
    // graduated arc member belongs.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "\"compacted_members\":"));

    // NEGATIVE: a node with no graduated members still carries the key, with an
    // EMPTY array — the schema is stable, and "none" is stated rather than
    // inferred from a key that is not there.
    try f.run(&.{ "tree", &prereq.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"compacted_members\":[]") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"compacted\":true") == null);
}

test "show: an arc prereq's progress counts its compacted members separately, and stays quiet with none" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // `dependent` needs two arcs: `drained` was fully built and compacted,
    // `fresh` has a live member and nothing graduated.
    const dependent = mintId();
    const drained = mintId();
    const fresh = mintId();
    const fresh_member = mintId();
    const g1 = ulid.mintAt(io, 9_000_001);
    const g2 = ulid.mintAt(io, 9_500_001);

    try f.store.append(.{ .add = .{ .id = dependent, .title = "needs both" } });
    try f.store.append(.{ .add = .{ .id = drained, .title = "Arc drained" } });
    try f.store.append(.{ .arcDeclare = .{ .id = drained, .declared = true } });
    try f.store.append(.{ .add = .{ .id = fresh, .title = "Arc fresh" } });
    try f.store.append(.{ .arcDeclare = .{ .id = fresh, .declared = true } });
    try f.store.append(.{ .dep = .{ .from = dependent, .to = drained } });
    try f.store.append(.{ .dep = .{ .from = dependent, .to = fresh } });
    try f.store.append(.{ .add = .{ .id = fresh_member, .title = "fresh slice" } });
    try f.store.append(.{ .in = .{ .task = fresh_member, .arc = fresh, .seq = 0 } });
    for ([_]Ulid{ g1, g2 }) |g| {
        try f.store.append(.{ .add = .{ .id = g, .title = "drained slice", .short = g.text[0..9] } });
        try f.store.append(.{ .in = .{ .task = g, .arc = drained, .seq = 0 } });
        try f.store.append(.{ .setState = .{ .id = g, .state = .archived } });
    }

    try f.run(&.{"compact"});
    try f.reopen();

    // POSITIVE: the drained arc reads `(0/0 done, +2 compacted)` — the bare
    // `(0/0 done)` it printed before is what an unsliced arc prints too.
    try f.run(&.{ "show", &dependent.text });
    try testing.expect(std.mem.find(u8, f.out.items, "Arc drained  (0/0 done, +2 compacted)") != null);
    // NEGATIVE, in the SAME output: the arc with nothing graduated keeps the
    // plain line. A suffix appended unconditionally fails here.
    try testing.expect(std.mem.find(u8, f.out.items, "Arc fresh  (0/1 done)") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "compacted)"));

    // The machine view states BOTH, because a stable schema is worth more to a
    // reader that branches than a quiet line is.
    try f.run(&.{ "show", &dependent.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"arc_progress\":{\"done\":0,\"total\":0,\"compacted\":2}") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"arc_progress\":{\"done\":0,\"total\":1,\"compacted\":0}") != null);
}

// ----- unknown-flag diagnostics (01M1FMMFZ) -----

test "add blames the flag that failed to parse, never the title (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The reported line, verbatim in shape: the ONE argument that is correct is
    // the title, and it used to be the one named. `--tags=a,b` must be.
    const title = "Fixture title that should not be blamed";
    try testing.expectEqual(
        cli.CliError.UnknownFlag,
        f.runExpectErr(&.{ "add", "--tags=a,b", title }),
    );
    try testing.expect(std.mem.find(u8, f.out.items, "--tags=a,b") != null);
    try testing.expect(std.mem.find(u8, f.out.items, title) == null);
    // And it names the spelling that was meant — the whole class of error is
    // reaching for the plural of a repeatable option.
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean '--tag'?") != null);

    // Nothing was minted: the refusal happens before any append.
    try testing.expectEqual(@as(usize, 0), f.store.count());
}

test "a near-miss flag is named on every verb, not just add (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "next", "--limt", "3" }));
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean '--limit'?") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "trk next --help") != null);

    // Far enough away to suggest nothing — a wrong guess is worse than none.
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "next", "--frobnicate" }));
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "--frobnicate") != null);
}

test "an =-joined value on a REAL flag says so instead of `unknown flag` (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "add", "--tag=ui", "T" }));
    try testing.expect(std.mem.find(u8, f.out.items, "=-joined") != null);
    // The repair is spelled out, values and all.
    try testing.expect(std.mem.find(u8, f.out.items, "--tag ui") != null);
}

test "add takes its title from the first BARE token, so flags may come first (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "add", "--tag", "ui", "Flags first", "--arc" });
    try testing.expectEqual(@as(usize, 1), f.store.count());
    const ids = try f.store.allIds(alloc);
    defer alloc.free(ids);
    const t = f.store.get(ids[0]).?;
    try testing.expectEqualStrings("Flags first", t.title);
    try testing.expectEqual(@as(usize, 1), t.tags.items.len);
    try testing.expectEqualStrings("ui", t.tags.items[0]);
    try testing.expect(f.store.isArc(ids[0]));
}

test "a SECOND bare token on add is an unquoted-title report, not `unknown flag` (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The shape a lost quote produces. It is a usage error, and the message has
    // to say which mistake it was — "unknown flag 'Two'" is exactly the
    // misdirection this task is about.
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "add", "One", "Two" }));
    try testing.expect(std.mem.find(u8, f.out.items, "exactly one positional") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "'Two'") != null);
    try testing.expectEqual(@as(usize, 0), f.store.count());
}

test "add with no bare token at all reports a MISSING title, not an unknown flag (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try testing.expectEqual(cli.CliError.MissingArgument, f.runExpectErr(&.{ "add", "--arc" }));
    try testing.expect(std.mem.find(u8, f.out.items, "needs a \"<title>\"") != null);
}

// Every flag in `Verb.flags` has to be documented in that verb's own help text,
// because the help text is what the diagnostic points the reader at ("trk <verb>
// --help lists the flags it takes") and what the MCP tool descriptions are built
// from. Same rule mcp_test.zig enforces for the tool schemas, one level up.
test "every Verb.flags entry appears in its verb's help text" {
    for (&cli.Cli.verbs) |*v| {
        for (v.flags) |fl| {
            if (!support.hasFlagToken(v.text, fl)) {
                std.debug.print("verb '{s}': flag '{s}' is not in its help text\n", .{ v.name, fl });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "resolve: an empty id and a malformed 26-char id (U, overflow) are BadId; I/L/O alias, and `show --ids -` classifies one as absent" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "some task" } });

    try testing.expectEqual(@as(anyerror, error.BadId), f.c.resolve("") catch |e| e);
    try testing.expect(std.mem.find(u8, f.out.items, "empty id") != null);
    const base = "0123456789ABCDEFGHJKMNPQRS"; // a well-formed id, then one letter swapped in at the end
    // U is no Crockford digit; a first char above 7 overflows 128 bits: both BadId.
    var bad_u: [ulid.len]u8 = base.*;
    bad_u[ulid.len - 1] = 'U';
    var overflow: [ulid.len]u8 = base.*;
    overflow[0] = '8';
    for ([_][]const u8{ &bad_u, &overflow }) |id| {
        f.out.clearRetainingCapacity();
        try testing.expectEqual(@as(anyerror, error.BadId), f.c.resolve(id) catch |e| e);
        try testing.expect(std.mem.find(u8, f.out.items, "is not a valid id") != null);
    }
    // I, L and O are Crockford aliases (1, 1, 0): well-formed, merely not a task.
    for ("ILO") |alias| {
        var id: [ulid.len]u8 = base.*;
        id[ulid.len - 1] = alias;
        try testing.expectEqual(@as(anyerror, error.NoSuchId), f.c.resolve(&id) catch |e| e);
    }

    // The same malformed id on `show --ids -` is an absent row, not an abort of the batch.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "{s}\n", .{&bad_u});
    try f.tmp.dir.writeFile(io, .{ .sub_path = "ids.txt", .data = buf.items });
    const file = try f.tmp.dir.openFile(io, "ids.txt", .{});
    defer file.close(io);
    f.c.stdin = file;
    defer f.c.stdin = null;
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", "--ids", "-", "--json" }));
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.value.array.items.len);
    try testing.expectEqualStrings("absent", p.value.array.items[0].object.get("resolution").?.string);
}

test "a dash-leading token in an ID slot reads as a misspelled flag, not a missing task (01M1FMMFZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "A" } });

    // `trk edit --titel x` used to answer "no task matches prefix '--titel'",
    // which sends the reader hunting for a task. No id begins with a dash.
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "edit", "--titel", "x" }));
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean '--title'?") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "no task matches") == null);

    // Verbs whose only positional is an id are covered by the same route.
    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "show", "--jsn" }));
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean '--json'?") != null);

    // A real id in the same slot is untouched.
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "A") != null);
}

// ----- --json carries the body (01M1FMN25) -----

test "next/list --json carry the full body, always, escaped (01M1FMN25)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();

    // The shape that made this matter: the discriminator is APPENDED, so it sits
    // at the tail of a body whose opening still reads like buildable work.
    const body =
        "First paragraph reads like ordinary buildable work.\n\nRULED: \"do not\" start this — \\ see above.";
    try f.store.append(.{ .add = .{ .id = a, .title = "alpha", .body = body } });
    try f.store.append(.{ .add = .{ .id = b, .title = "beta" } }); // no body at all

    for ([_][]const u8{ "next", "list" }) |verb| {
        try f.run(&.{ verb, "--json" });
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        const arr = parsed.value.array;
        try testing.expectEqual(@as(usize, 2), arr.items.len);

        var saw_a = false;
        var saw_b = false;
        for (arr.items) |row| {
            const o = row.object;
            // Present on EVERY row, empty string included — a consumer indexes
            // it without a guard, which a sometimes-omitted key would not allow.
            const got = o.get("body") orelse return error.TestUnexpectedResult;
            if (std.mem.eql(u8, o.get("title").?.string, "alpha")) {
                saw_a = true;
                // Round-trips byte-for-byte through the hand-rolled escaper:
                // newlines, quotes and a backslash all survive.
                try testing.expectEqualStrings(body, got.string);
            } else {
                saw_b = true;
                try testing.expectEqualStrings("", got.string);
            }
        }
        try testing.expect(saw_a and saw_b);
    }
}

// ----- tombstones --rebuild recovers arc memberships (01M2V2TYC) -----

test "tombstones --rebuild recovers ARC MEMBERSHIPS, so tree's compacted-members block works for pre-index compactions too (01M2V2TYC)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const member = mintId();
    const dropped_member = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "the arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = member, .title = "graduated slice", .short = member.text[0..9] } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .setState = .{ .id = member, .state = .archived } });
    // A member whose membership was RETRACTED before it graduated. `unin` is a
    // permanent tombstone in the fold regardless of append order, so the
    // reconstruction must not resurrect it just because an `in` is in history.
    try f.store.append(.{ .add = .{ .id = dropped_member, .title = "never really in it" } });
    try f.store.append(.{ .in = .{ .task = dropped_member, .arc = arc, .seq = 2 } });
    try f.store.append(.{ .unin = .{ .task = dropped_member, .arc = arc } });
    try f.store.append(.{ .setState = .{ .id = dropped_member, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "tracker log before the compact");

    try f.run(&.{"compact"});
    try f.reopen();

    // The pre-index era, asserted rather than assumed: the compact happened,
    // no tombstone was ever written, and `tree` says nothing about the member.
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.reopen();
    try testing.expectEqual(@as(usize, 0), f.store.tombstones.items.len);
    try f.run(&.{ "tree", &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members") == null);
    // And in THAT state — no index at all — the emptiness says so rather than
    // passing itself off as "this arc had no graduated members".
    try testing.expect(std.mem.find(u8, f.out.items, "no tombstone index in this store") != null);

    // The recovery. This is what used to come back with "arcs":[] for every row.
    try f.run(&.{ "tombstones", "--rebuild" });
    try f.run(&.{ "tree", &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members (1)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "graduated slice") != null);
    // The `unin`'d one is NOT a member — same rule the fold applies.
    try testing.expect(std.mem.find(u8, f.out.items, "never really in it") == null);
    // It is still entombed, though: it existed, and `show` must still answer.
    try testing.expectEqual(
        @as(anyerror, error.CompactedId),
        f.runExpectErr(&.{ "show", &dropped_member.text }),
    );

    // The hint is gone now that the index has something in it: a populated
    // index with no hit for THIS arc is a real answer, not a silence. Asserted
    // on a second, never-compacted arc in the same store, which is the only
    // shape that distinguishes the two.
    const quiet_arc = mintId();
    try f.store.append(.{ .add = .{ .id = quiet_arc, .title = "never compacted" } });
    try f.store.append(.{ .arcDeclare = .{ .id = quiet_arc, .declared = true } });
    try f.run(&.{ "tree", &quiet_arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "no tombstone index") == null);
}

test "tombstones --rebuild UPGRADES a membership-less record left by the older reconstruction (01M2V2TYC)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const member = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "the arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = member, .title = "graduated slice" } });
    try f.store.append(.{ .in = .{ .task = member, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .setState = .{ .id = member, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "tracker log before the compact");

    try f.run(&.{"compact"});
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.reopen();
    try f.run(&.{ "tombstones", "--rebuild" });

    // Reproduce EXACTLY what the older `--rebuild` wrote, by taking what the
    // new one wrote and blanking the memberships. Doing it this way rather than
    // hand-rolling a line keeps the fixture honest if the record format moves.
    {
        const bytes = try f.tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", alloc, .unlimited);
        defer alloc.free(bytes);
        var stale: std.ArrayList(u8) = .empty;
        defer stale.deinit(alloc);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const open_at = std.mem.find(u8, line, "\"arcs\":[").?;
            const close_at = std.mem.findScalarPos(u8, line, open_at, ']').?;
            try stale.appendSlice(alloc, line[0 .. open_at + "\"arcs\":[".len]);
            try stale.appendSlice(alloc, line[close_at..]);
            try stale.append(alloc, '\n');
        }
        try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = stale.items, .flags = .{} });
    }
    try f.reopen();

    // RED baseline: the record is there, the membership is not, and `tree` is
    // silent — the measured Enix state after the one-time rebuild (2521 records,
    // every one with "arcs":[]).
    try testing.expect(f.store.tombstones.items.len != 0);
    try f.run(&.{ "tree", &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members") == null);

    // Re-running the rebuild repairs it in place of skipping it. Without the
    // upgrade rule this reports "0 new, 0 upgraded" and the block stays empty
    // forever — the fix would only ever reach stores that had never rebuilt.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 new tombstone(s) recorded") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "1 existing record(s) upgraded") != null);
    try f.run(&.{ "tree", &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted members (1)") != null);

    // And now it settles: a third run has nothing left to improve.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 existing record(s) upgraded") != null);
}

// ----- compact --dry-run (01M1FMNSZ) -----

test "compact --dry-run names exactly what the real run would collect, and writes nothing (01M1FMNSZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const keeper = mintId();
    const done_one = mintId();
    const goner = mintId();
    const ghost = mintId();
    try f.store.append(.{ .add = .{ .id = keeper, .title = "still open" } });
    // `done` is NOT collectable — it is a satisfied prereq and the un-graduated
    // changelog queue. A preview that listed it would be a lie about the run.
    try f.store.append(.{ .add = .{ .id = done_one, .title = "finished, not graduated" } });
    try f.store.append(.{ .setState = .{ .id = done_one, .state = .done } });
    try f.store.append(.{ .add = .{ .id = goner, .title = "graduated work", .short = goner.text[0..9] } });
    try f.store.append(.{ .setState = .{ .id = goner, .state = .archived } });
    // A ghost: events about an id that was never `add`ed. Collectable too, and
    // classified by what it is rather than by its placeholder `open` state.
    try f.store.append(.{ .setBody = .{ .id = ghost, .body = "residue" } });

    const before = try f.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(before);

    try f.run(&.{ "compact", "--dry-run" });
    const preview = try alloc.dupe(u8, f.out.items);
    defer alloc.free(preview);

    try testing.expect(std.mem.find(u8, preview, "2 task(s) WOULD be collected") != null);
    try testing.expect(std.mem.find(u8, preview, "graduated work") != null);
    try testing.expect(std.mem.find(u8, preview, &goner.text) != null);
    try testing.expect(std.mem.find(u8, preview, &ghost.text) != null);
    try testing.expect(std.mem.find(u8, preview, "ghost") != null);
    try testing.expect(std.mem.find(u8, preview, "still open") == null);
    try testing.expect(std.mem.find(u8, preview, "finished, not graduated") == null);
    // It says the part a tombstone cannot answer, which is the whole reason the
    // external-citation problem survives the tombstone index.
    try testing.expect(std.mem.find(u8, preview, "final body is kept in .tracker/tombstone-bodies.jsonl") != null);

    // Nothing was written: not the log, not a snapshot, not a tombstone file.
    const after = try f.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, ".tracker/snapshot.jsonl", .{}));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, ".tracker/tombstones.jsonl", .{}));

    // And the preview agreed with the run: the same two ids, now actually gone
    // and actually entombed. This is the assertion the shared `collectableRows`
    // exists for — a preview that can disagree with the run is unusable.
    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expectEqual(@as(usize, 2), f.store.tombstones.items.len);
    try testing.expect(f.store.lookupTombstone(&goner.text) == .one);
    try testing.expect(f.store.lookupTombstone(&ghost.text) == .one);
    try testing.expect(f.store.get(keeper) != null);
    try testing.expect(f.store.get(done_one) != null);
}

test "compact --dry-run on a store with nothing to collect says so (01M1FMNSZ)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.run(&.{ "add", "still open" });

    try f.run(&.{ "compact", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "nothing to collect") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "WOULD be collected") == null);
}

// ----- list --arc reports compacted members (01M2V2TSA) -----

test "list --arc reports an arc's compacted members; next and render deliberately do not (01M2V2TSA)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const graduated = mintId();
    const live = mintId();
    const finished = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Ship v2" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = graduated, .title = "graduated slice" } });
    try f.store.append(.{ .in = .{ .task = graduated, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .add = .{ .id = live, .title = "live slice" } });
    try f.store.append(.{ .in = .{ .task = live, .arc = arc, .seq = 2 } });
    // A `done` member: proof that `list` already shows closed work, which is
    // what makes the compacted one's absence an inconsistency and not a policy.
    try f.store.append(.{ .add = .{ .id = finished, .title = "finished slice" } });
    try f.store.append(.{ .in = .{ .task = finished, .arc = arc, .seq = 3 } });
    try f.store.append(.{ .setState = .{ .id = finished, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = graduated, .state = .archived } });

    try f.run(&.{"compact"});
    try f.reopen();

    try f.run(&.{ "list", "--arc", &arc.text, "--all" });
    try testing.expect(std.mem.find(u8, f.out.items, "live slice") != null);
    // `--all`, because completed work is hidden by default (01M2VPC6K). The
    // `done` member is the point of this assertion: it is what makes the
    // COMPACTED member's absence an inconsistency rather than a policy — even
    // asked for explicitly, a compacted member never appears as a row.
    try testing.expect(std.mem.find(u8, f.out.items, "finished slice") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "+1 compacted member(s) not shown") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "names them") != null);

    // --json: the same fact, as a row a consumer filters on one key.
    try f.run(&.{ "list", "--arc", &arc.text, "--json", "--all" });
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        const rows = parsed.value.array;
        var compacted: usize = 0;
        var seen_graduated = false;
        for (rows.items) |row| {
            if (row.object.get("compacted")) |c| {
                if (c.bool) {
                    compacted += 1;
                    if (std.mem.eql(u8, row.object.get("title").?.string, "graduated slice"))
                        seen_graduated = true;
                }
            }
        }
        try testing.expectEqual(@as(usize, 1), compacted);
        try testing.expect(seen_graduated);
        // Filtering that one key yields exactly the pre-fix output.
        try testing.expectEqual(@as(usize, 4), rows.items.len);
    }

    // BOTH DIRECTIONS, the shape 01M29P5T7 used: an arc that never had a
    // graduated member must read differently from one that did. Otherwise the
    // footer proves nothing about the arc it is attached to.
    const quiet = mintId();
    try f.store.append(.{ .add = .{ .id = quiet, .title = "Never sliced" } });
    try f.store.append(.{ .arcDeclare = .{ .id = quiet, .declared = true } });
    try f.run(&.{ "list", "--arc", &quiet.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted member") == null);

    // And the two views Scott scoped OUT stay silent (2026-09-18): `next` is a
    // ready frontier, `render` projects only not-yet-built work.
    try f.run(&.{ "next", "--arc", &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted") == null);
    try f.run(&.{ "render", "--out", "TODO.md" });
    const md = try f.tmp.dir.readFileAlloc(io, "TODO.md", alloc, .unlimited);
    defer alloc.free(md);
    try testing.expect(std.mem.find(u8, md, "compacted") == null);
}

test "list --arc: compacted members pass the same filters as live rows, never widening them (01M31H1JA)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const arc = mintId();
    const open_q = mintId();
    const open_work = mintId();
    const gone_a = mintId();
    const gone_d = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = open_q, .title = "open fork", .tags = &.{"t"} } });
    try f.store.append(.{ .decisionDeclare = .{ .id = open_q, .declared = true } });
    try f.store.append(.{ .add = .{ .id = open_work, .title = "open work" } });
    try f.store.append(.{ .add = .{ .id = gone_a, .title = "archived work", .tags = &.{"t"} } });
    try f.store.append(.{ .add = .{ .id = gone_d, .title = "dropped work" } });
    for ([_]Ulid{ open_q, open_work, gone_a, gone_d }) |m| try f.store.append(.{ .in = .{ .task = m, .arc = arc } });
    try f.store.append(.{ .setState = .{ .id = gone_a, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = gone_d, .state = .dropped } });
    try f.run(&.{"compact"});
    try f.reopen();

    // Rows below count the arc root too: it is its own member.
    const Case = struct { args: []const []const u8, rows: usize, compacted: usize };
    const cases = [_]Case{
        // The measured shape: `--state open` returned the tombstones too.
        .{ .args = &.{ "--state", "open" }, .rows = 3, .compacted = 0 },
        .{ .args = &.{ "--decision", "--state", "open" }, .rows = 1, .compacted = 0 },
        // The default hides completed work; a tombstone is always completed.
        .{ .args = &.{}, .rows = 3, .compacted = 0 },
        // Asked for by end state, they come back — just the matching one.
        .{ .args = &.{ "--state", "archived" }, .rows = 1, .compacted = 1 },
        .{ .args = &.{ "--state", "dropped" }, .rows = 1, .compacted = 1 },
        .{ .args = &.{"--all"}, .rows = 5, .compacted = 2 },
        // A record that keeps no tags or decision flag cannot satisfy them.
        .{ .args = &.{ "--all", "--decision" }, .rows = 1, .compacted = 0 },
        .{ .args = &.{ "--all", "--tag", "t" }, .rows = 1, .compacted = 0 },
        // Search terms: its title is what it keeps.
        .{ .args = &.{ "--all", "archived" }, .rows = 1, .compacted = 1 },
        .{ .args = &.{ "--all", "--limit", "4" }, .rows = 4, .compacted = 1 },
    };
    for (cases) |cs| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(alloc);
        try argv.appendSlice(alloc, &.{ "list", "--arc", &arc.text, "--json" });
        try argv.appendSlice(alloc, cs.args);
        try f.run(argv.items);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        var compacted: usize = 0;
        for (parsed.value.array.items) |row| {
            if (row.object.get("compacted") != null) compacted += 1;
        }
        testing.expectEqual(cs.rows, parsed.value.array.items.len) catch |e| {
            std.debug.print("case {any}: {s}\n", .{ cs.args, f.out.items });
            return e;
        };
        try testing.expectEqual(cs.compacted, compacted);
    }

    // The human footer counts the same admitted set.
    try f.run(&.{ "list", "--arc", &arc.text, "--state", "open" });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted member") == null);
    try f.run(&.{ "list", "--arc", &arc.text, "--state", "dropped" });
    try testing.expect(std.mem.find(u8, f.out.items, "+1 compacted member(s)") != null);
    try f.run(&.{ "list", "--arc", &arc.text, "--all" });
    try testing.expect(std.mem.find(u8, f.out.items, "+2 compacted member(s)") != null);
}

test "list/next --json rows carry every edge, so a client-side join is never vacuous (01M32AJ90)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gated = mintId();
    const free = mintId();
    try f.store.append(.{ .add = .{ .id = gated, .title = "gated work" } });
    try f.store.append(.{ .add = .{ .id = free, .title = "free work" } });
    try f.run(&.{ "decision", "which way?", "--from", &gated.text });
    const did = try ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));

    // The measured join: open decisions x their `raised_by`, to drop the tasks
    // that raised one. With the field absent it matched 0 of 221.
    try f.run(&.{ "list", "--json", "--decision", "--state", "open" });
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        const rows = parsed.value.array.items;
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expect(rows[0].object.get("decision").?.bool);
        const by = rows[0].object.get("raised_by").?.array.items;
        try testing.expectEqual(@as(usize, 1), by.len);
        try testing.expectEqualStrings(&gated.text, by[0].string);
    }
    // And from the other side, on a `next` row; every edge key is PRESENT on a
    // task with no edges at all — an empty array, never an absent field.
    try f.run(&.{ "next", "--json" });
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        var saw_gated = false;
        for (parsed.value.array.items) |row| {
            const o = row.object;
            for ([_][]const u8{ "raises", "raised_by", "prereqs", "dependents", "arcs", "docrefs" }) |k| {
                try testing.expect(o.get(k) != null);
            }
            if (std.mem.eql(u8, o.get("id").?.string, &gated.text)) {
                saw_gated = true;
                try testing.expectEqualStrings(&did.text, o.get("raises").?.array.items[0].string);
            } else {
                try testing.expectEqual(@as(usize, 0), o.get("raises").?.array.items.len);
            }
        }
        try testing.expect(saw_gated);
    }
}

test "list/next: --not-word excludes by title+body+tags, --offset pages, --no-body swaps body for body_len (01M32AJ90)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var ids: [5]Ulid = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = mintId();
        const body: []const u8 = if (i % 2 == 0) "REC-BOT: annotated" else "not yet";
        try f.store.append(.{ .add = .{ .id = id.*, .title = "task", .body = body } });
    }

    // --not-word: "body does NOT contain X", the sweep that needed a shell.
    for ([_][]const u8{ "list", "next" }) |verb| {
        try f.run(&.{ verb, "--json", "--not-word", "rec-bot" });
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
        for (parsed.value.array.items) |row| {
            try testing.expectEqualStrings("not yet", row.object.get("body").?.string);
        }
    }

    // --offset + --limit: pages cover the whole set once, in order, and a
    // short page is the last.
    for ([_][]const u8{ "list", "next" }) |verb| {
        var seen: std.ArrayList([]const u8) = .empty;
        defer {
            for (seen.items) |x| alloc.free(x);
            seen.deinit(alloc);
        }
        // Bounded: a broken --offset returns full pages forever, and that
        // must fail here, not hang the suite.
        var off: usize = 0;
        while (off <= 10) : (off += 2) {
            var buf: [8]u8 = undefined;
            const o = try std.mem.print(&buf, "{d}", .{off});
            try f.run(&.{ verb, "--json", "--limit", "2", "--offset", o });
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
            defer parsed.deinit();
            for (parsed.value.array.items) |row| try seen.append(alloc, try alloc.dupe(u8, row.object.get("id").?.string));
            if (parsed.value.array.items.len < 2) break;
        }
        try testing.expectEqual(@as(usize, 5), seen.items.len);
        for (seen.items, 0..) |a, i| for (seen.items[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a, b));
    }

    // --no-body: no body key, and body_len still says there is one.
    try f.run(&.{ "list", "--json", "--no-body" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"body\":") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"body_len\":18") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"body_len\":7") != null);
}

// ----- trk decision (01M2VFV83) -----

test "trk decision: raises a node, separates provenance from blocking, prints only the id" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const work = mintId();
    const other = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "the display fix" } });
    try f.store.append(.{ .add = .{ .id = other, .title = "unrelated work" } });

    try f.run(&.{ "decision", "does TODO.md want the annotation?", "--from", &work.text, "--blocks", &work.text });
    // Scriptable like `add`: stdout is the id and nothing else.
    const printed = std.mem.trimEnd(u8, f.out.items, "\n");
    try testing.expectEqual(@as(usize, 26), printed.len);
    const d = try tracker.ulid.parse(printed);

    try testing.expect(f.store.isDecision(d));
    try testing.expectEqualStrings("does TODO.md want the annotation?", f.store.get(d).?.title);

    // Provenance and blocking are SEPARATE relations that happen to coincide
    // here — and coinciding is exactly the shape that would be a cycle if
    // provenance were spelled as a dep.
    const raisers = try f.store.raisersOf(alloc, d);
    defer alloc.free(raisers);
    try testing.expectEqual(@as(usize, 1), raisers.len);
    try testing.expect(raisers[0].eql(work));
    const rdeps = try f.store.reverseDeps(alloc, d);
    defer alloc.free(rdeps);
    try testing.expectEqual(@as(usize, 1), rdeps.len);
    try testing.expect(rdeps[0].eql(work));

    // --from alone must NOT block: a fork noticed while doing a task usually
    // does not stop it, which is why blocking is opt-in.
    try f.run(&.{ "decision", "should trk support multi-user?", "--from", &other.text });
    const d2 = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    const rdeps2 = try f.store.reverseDeps(alloc, d2);
    defer alloc.free(rdeps2);
    try testing.expectEqual(@as(usize, 0), rdeps2.len);
    // ...and it says so, on stderr, so a blocking fork filed without --blocks
    // is not silently inert.
    try testing.expect(std.mem.find(u8, f.warn.items, "blocks nothing") != null);

    // A standalone decision is legal: not every fork comes out of a task.
    try f.run(&.{ "decision", "what should the release cadence be?" });
    try testing.expect(f.store.isDecision(try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"))));
}

test "trk decision positives: --seq lands on the arc membership, --body and --tag are stored, -v prints the friendly form" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "the arc" } });
    try f.run(&.{ "arc", &arc.text });

    try f.run(&.{ "decision", "which way?", "--in", &arc.text, "--seq", "7", "--body", "detail text", "--tag", "ui", "--tag", "db" });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    const t = f.store.get(d).?;
    try testing.expectEqualStrings("detail text", t.body);
    try testing.expectEqual(@as(usize, 2), t.tags.items.len);
    try testing.expectEqualStrings("ui", t.tags.items[0]);
    try testing.expectEqualStrings("db", t.tags.items[1]);
    var seq_seen = false;
    for (f.store.ins.items) |e| if (e.task.eql(d) and e.arc.eql(arc)) {
        try testing.expectEqual(@as(i32, 7), e.seq);
        seq_seen = true;
    };
    try testing.expect(seq_seen);

    for ([_][]const u8{ "-v", "--verbose" }) |flag| {
        try f.run(&.{ "decision", "another?", flag });
        try testing.expect(std.mem.startsWith(u8, f.out.items, "raised decision "));
    }
}

test "trk decision: a bad --from/--blocks/--in fails BEFORE minting (no half-built decision)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "work" } });

    try testing.expectEqual(
        cli.CliError.NoSuchId,
        f.runExpectErr(&.{ "decision", "q?", "--from", "ZZZZZZZZZ" }),
    );
    try testing.expectEqual(
        cli.CliError.NoSuchId,
        f.runExpectErr(&.{ "decision", "q?", "--blocks", "ZZZZZZZZZ" }),
    );
    // --in must name an ALREADY-DECLARED arc, same rule as `add`.
    try testing.expectEqual(
        cli.CliError.UndeclaredArc,
        f.runExpectErr(&.{ "decision", "q?", "--in", &work.text }),
    );
    // Nothing was minted by any of the three.
    try testing.expectEqual(@as(usize, 1), f.store.count());
}

test "trk decision: a decision cannot be leased, submitted, or made an arc" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{ "decision", "a fork" });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));

    // A question is not work: leasing one would start stale/release bookkeeping
    // on something nobody is building.
    try testing.expectEqual(
        @as(anyerror, error.DecisionNotWork),
        f.runExpectErr(&.{ "state", &d.text, "claimed", "--holder", "lane-1" }),
    );
    try testing.expect(std.mem.find(u8, f.out.items, "is a DECISION, not work") != null);
    try testing.expectEqual(
        @as(anyerror, error.DecisionNotWork),
        f.runExpectErr(&.{ "state", &d.text, "submitted" }),
    );

    // An arc contains work; a decision is a question about it. `rule` closes its
    // target, so a task that were both would close an arc with members open.
    try testing.expectEqual(
        @as(anyerror, error.DecisionNotArc),
        f.runExpectErr(&.{ "arc", &d.text }),
    );
    try testing.expect(std.mem.find(u8, f.out.items, "cannot also be an arc") != null);
}

// ----- decisions in the views (01M2VFV84) -----

test "next excludes decisions AND says what it withheld; both halves, because exclusion alone is a regression" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "the display fix" } });

    try f.run(&.{ "decision", "does TODO.md want the annotation?", "--from", &work.text, "--blocks", &work.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));

    try f.run(&.{"next"});
    // The question is not offered as work...
    try testing.expect(std.mem.find(u8, f.out.items, "does TODO.md want") == null);
    // ...and neither is the work it blocks...
    try testing.expect(std.mem.find(u8, f.out.items, "the display fix") == null);
    // ...but the frontier does NOT go silently empty. This is the half that
    // makes the exclusion an improvement rather than a hidden hole: the old
    // --not-tag convention was opt-in and left the fork visible in a bare next.
    try testing.expect(std.mem.find(u8, f.out.items, "1 task(s) withheld") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "1 pending decision(s)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "list --decision --state open") != null);

    // Ruling it releases the work and the tail goes away — no second command.
    try f.run(&.{ "rule", &d.text, "RULED: list --arc only" });
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "the display fix") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "withheld") == null);
    // A RULED decision still never surfaces: exclusion tracks the declaration,
    // which is nature and survives the ruling.
    try testing.expect(std.mem.find(u8, f.out.items, "does TODO.md want") == null);
}

test "the withheld tail counts only work blocked SOLELY by decisions, and is silent otherwise" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const also_waiting = mintId();
    const unfinished = mintId();
    try f.store.append(.{ .add = .{ .id = also_waiting, .title = "waits on both" } });
    try f.store.append(.{ .add = .{ .id = unfinished, .title = "ordinary unfinished work" } });
    try f.store.append(.{ .dep = .{ .from = also_waiting, .to = unfinished } });

    try f.run(&.{ "decision", "a fork", "--blocks", &also_waiting.text });

    try f.run(&.{"next"});
    // `also_waiting` is blocked by BOTH a decision and unfinished work, so
    // ruling the fork would not release it — claiming it as withheld-by-decision
    // would overstate what a ruling buys.
    try testing.expect(std.mem.find(u8, f.out.items, "withheld") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "ordinary unfinished work") != null);

    // And with no decisions in play at all the tail never appears.
    var g = try Fixture.init(alloc);
    defer g.deinit();
    const plain = mintId();
    try g.store.append(.{ .add = .{ .id = plain, .title = "just work" } });
    try g.run(&.{"next"});
    try testing.expect(std.mem.find(u8, g.out.items, "withheld") == null);
}

test "a decision reads as [?] in list, tree and TODO.md — never as an ordinary work bullet" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Ship v2" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = work, .title = "the display fix" } });
    try f.store.append(.{ .in = .{ .task = work, .arc = arc, .seq = 1 } });

    // No --in: this decision reaches the arc purely by needs-REACHABILITY
    // (membersOf closes over needs), which is exactly the path that would have
    // put a question into TODO.md looking like a slice.
    try f.run(&.{ "decision", "does TODO.md want the annotation?", "--from", &work.text, "--blocks", &work.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));

    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "[?] ") != null);

    try f.run(&.{ "tree", &arc.text });
    try testing.expect(std.mem.find(u8, f.out.items, "[?]") != null);

    try f.run(&.{ "render", "--out", "TODO.md" });
    const md = try f.tmp.dir.readFileAlloc(io, "TODO.md", alloc, .unlimited);
    defer alloc.free(md);
    // It IS in the projection (reachability put it there) — the point is that
    // it does not read as buildable work.
    try testing.expect(std.mem.find(u8, md, "does TODO.md want") != null);
    try testing.expect(std.mem.find(u8, md, "[?]") != null);

    // Once ruled it is `done` and reads like anything else finished: the marker
    // tracks "awaiting a call", not the declaration.
    try f.run(&.{ "rule", &d.text, "RULED: no" });
    try f.run(&.{ "list", "--state", "done" });
    try testing.expect(std.mem.find(u8, f.out.items, "[?]") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "[x]") != null);
}

// ----- decisions survive compaction (01M2VFW5F) -----

test "a compacted RAISER's provenance survives on the task side, and a live decision can still find it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // The case the task-side `raised` field exists for: the raiser graduates
    // and is collected while the decision it raised is STILL LIVE.
    // `serializeState` drops every edge with a collected endpoint, so without
    // the tombstone recording it on the raiser's own record, the surviving
    // decision silently loses all trace of where it came from.
    const raiser = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "the display fix", .short = raiser.text[0..9] } });
    try f.run(&.{ "decision", "does TODO.md want the annotation?", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));

    try f.store.append(.{ .setState = .{ .id = raiser, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();

    // The raiser is gone from the live graph...
    try testing.expect(f.store.get(raiser) == null);
    // ...the decision is still live, and still knows who asked.
    try testing.expect(f.store.get(d) != null);
    const live_raisers = try f.store.raisersOf(alloc, d);
    defer alloc.free(live_raisers);
    try testing.expectEqual(@as(usize, 0), live_raisers.len); // the edge died with the raiser
    const gone = try f.store.compactedRaisers(alloc, d);
    defer alloc.free(gone);
    try testing.expectEqual(@as(usize, 1), gone.len);
    try testing.expect(gone[0].id.eql(raiser));

    try f.run(&.{ "show", &d.text });
    try testing.expect(std.mem.find(u8, f.out.items, "DECISION") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "compacted:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "the display fix") != null);

    try f.run(&.{ "show", &d.text, "--json" });
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("decision").?.bool);
    try testing.expectEqual(@as(usize, 1), parsed.value.object.get("raised_by").?.array.items.len);
}

test "tombstones --rebuild recovers `raised` too, and UPGRADES a record written without it (01M2VFW5F)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const raiser = mintId();
    const retracted = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "the raiser", .short = raiser.text[0..9] } });
    try f.run(&.{ "decision", "a live fork", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    // A provenance edge that was RETRACTED: `unraises` is a permanent tombstone
    // for the pair, so the reconstruction must not resurrect it just because a
    // `raises` exists somewhere in history — the same rule as `in`/`unin`.
    try f.store.append(.{ .add = .{ .id = retracted, .title = "mis-attributed" } });
    try f.store.append(.{ .raises = .{ .task = retracted, .decision = d } });
    try f.store.append(.{ .unraises = .{ .task = retracted, .decision = d } });
    try f.store.append(.{ .setState = .{ .id = raiser, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "before the compact");

    try f.run(&.{"compact"});
    // Reproduce a record written by a reconstruction that predates `raised`, by
    // blanking the field the real one just wrote.
    {
        const bytes = try f.tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", alloc, .unlimited);
        defer alloc.free(bytes);
        var stale: std.ArrayList(u8) = .empty;
        defer stale.deinit(alloc);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const open_at = std.mem.find(u8, line, "\"raised\":[").?;
            const close_at = std.mem.findScalarPos(u8, line, open_at, ']').?;
            try stale.appendSlice(alloc, line[0 .. open_at + "\"raised\":[".len]);
            try stale.appendSlice(alloc, line[close_at..]);
            // src=compact would be authoritative and never upgraded; the state
            // being repaired is a git-history reconstruction.
            const out = try std.mem.replaceOwned(u8, alloc, stale.items, "\"src\":\"compact\"", "\"src\":\"git-history\"");
            defer alloc.free(out);
            stale.clearRetainingCapacity();
            try stale.appendSlice(alloc, out);
            try stale.append(alloc, '\n');
        }
        try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = stale.items, .flags = .{} });
    }
    try f.reopen();

    // RED baseline: the record exists, the provenance does not.
    const before = try f.store.compactedRaisers(alloc, d);
    defer alloc.free(before);
    try testing.expectEqual(@as(usize, 0), before.len);

    // The rebuild repairs it in place instead of skipping it by id.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 existing record(s) upgraded") != null);
    const after = try f.store.compactedRaisers(alloc, d);
    defer alloc.free(after);
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expect(after[0].id.eql(raiser));

    // The retracted edge was NOT resurrected.
    for (f.store.tombstones.items) |tb| {
        if (tb.id.eql(retracted)) try testing.expectEqual(@as(usize, 0), tb.raised.len);
    }

    // And it settles: nothing left to improve.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 existing record(s) upgraded") != null);
}

// ----- trk migrate-decisions (01M2VFX26) -----

test "migrate-decisions splits a tagged CARRIER without guessing which sentence is the fork" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const carrier = mintId();
    try f.store.append(.{ .add = .{
        .id = carrier,
        .title = "the display fix",
        .body = "Built it. OPEN QUESTION: does TODO.md want the annotation?",
        .short = carrier.text[0..9],
    } });
    try f.store.append(.{ .tag = .{ .id = carrier, .tag = "scott-decision" } });
    try f.store.append(.{ .tag = .{ .id = carrier, .tag = "ui" } });

    try f.run(&.{ "migrate-decisions", "--from-tag", "scott-decision" });

    // The CARRIER stays work, untouched apart from losing the tag. Declaring it
    // a decision outright would let `rule` close unbuilt work.
    const c = f.store.get(carrier).?;
    try testing.expect(!f.store.isDecision(carrier));
    try testing.expectEqualStrings("Built it. OPEN QUESTION: does TODO.md want the annotation?", c.body);
    try testing.expectEqual(tracker.State.open, c.state);
    for (c.tags.items) |tg| try testing.expect(!std.mem.eql(u8, tg, "scott-decision"));
    var kept_ui = false;
    for (c.tags.items) |tg| {
        if (std.mem.eql(u8, tg, "ui")) kept_ui = true;
    }
    try testing.expect(kept_ui);

    // A decision node now exists, declared, and wired back by provenance.
    const raised = try f.store.raisedBy(alloc, carrier);
    defer alloc.free(raised);
    try testing.expectEqual(@as(usize, 1), raised.len);
    const d = raised[0];
    try testing.expect(f.store.isDecision(d));
    // A SCAFFOLD: no body text copied, nothing parsed out of the carrier. The
    // title points back at where it came from so a human can retitle it.
    try testing.expectEqualStrings("", f.store.get(d).?.body);
    try testing.expect(std.mem.find(u8, f.store.get(d).?.title, "the display fix") != null);

    // Idempotent: the tag is gone, so a second run splits nothing.
    try f.run(&.{ "migrate-decisions", "--from-tag", "scott-decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 tagged task(s) split") != null);
    const raised2 = try f.store.raisedBy(alloc, carrier);
    defer alloc.free(raised2);
    try testing.expectEqual(@as(usize, 1), raised2.len);
}

test "migrate-decisions REPORTS prose forks and files nothing from the scan" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const prose = mintId();
    const clean = mintId();
    try f.store.append(.{
        .add = .{
            .id = prose,
            .title = "other work",
            // Not colon-glued: the shape the old guard's classifier called
            // "prose-shaped" and would have let through if its refusal had ever
            // been narrowed. The finder is case-insensitive over hand-written prose.
            .body = "Done.\nfix note — the seq ordering under a standing arc is still wrong.",
        },
    });
    try f.store.append(.{ .add = .{ .id = clean, .title = "ordinary", .body = "nothing to see" } });

    const before = f.store.count();
    try f.run(&.{ "migrate-decisions", "--from-tag", "scott-decision" });

    try testing.expect(std.mem.find(u8, f.out.items, "prose fork?") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "seq ordering under a standing arc") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "other work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "ordinary") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "REPORTED, never filed") != null);

    // FILES NOTHING. Only a human knows which sentence is the fork, and
    // guessing is the failure the whole mechanism exists to end.
    try testing.expectEqual(before, f.store.count());
    try testing.expect(!f.store.isDecision(prose));
}

test "migrate-decisions: --from-tag is required (trk ships no project's vocabulary), and --dry-run writes nothing" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const carrier = mintId();
    try f.store.append(.{ .add = .{ .id = carrier, .title = "carrier" } });
    try f.store.append(.{ .tag = .{ .id = carrier, .tag = "needs-alice" } });

    try testing.expectEqual(
        cli.CliError.MissingArgument,
        f.runExpectErr(&.{"migrate-decisions"}),
    );
    try testing.expect(std.mem.find(u8, f.out.items, "trk ships no default") != null);

    // Any repo's own tag works — the vocabulary is the caller's.
    const before = f.store.count();
    try f.run(&.{ "migrate-decisions", "--from-tag", "needs-alice", "--dry-run" });
    try testing.expect(std.mem.find(u8, f.out.items, "would split") != null);
    try testing.expectEqual(before, f.store.count());
    try testing.expectEqual(@as(usize, 1), f.store.get(carrier).?.tags.items.len);

    try f.run(&.{ "migrate-decisions", "--from-tag", "needs-alice" });
    try testing.expectEqual(before + 1, f.store.count());
    try testing.expectEqual(@as(usize, 0), f.store.get(carrier).?.tags.items.len);
}

// ----- a ruled decision graduates, and the RULING is what graduates (01M2VPC6K) -----

test "archiving a ruled decision publishes the RULING, not just the question" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "real work" } });

    try f.run(&.{ "decision", "way A or way B?", "--blocks", &work.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.run(&.{ "rule", &d.text, "RULED: way A, because B cannot express the standing case." });

    try f.run(&.{ "archive", "--out", "CL.md" });
    const cl = try f.tmp.dir.readFileAlloc(io, "CL.md", alloc, .unlimited);
    defer alloc.free(cl);

    // The ANSWER is the record. Before this, the bullet was built from the
    // title — so archiving a decision published the question and destroyed the
    // ruling, which is the node's entire value.
    try testing.expect(std.mem.find(u8, cl, "RULED: way A, because B cannot express") != null);
    try testing.expect(std.mem.find(u8, cl, "way A or way B?") != null);

    // And it did graduate — decisions are disposable BECAUSE the ruling landed.
    try f.reopen();
    try testing.expectEqual(tracker.State.archived, f.store.get(d).?.state);
}

test "archive.decisions_out routes a decision by NATURE, with no tag to forget" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{
        .sub_path = "config.json",
        .data = "{ \"archive\": { \"out\": \"CHANGELOG.md\", \"decisions_out\": \"DECISIONS.md\" } }",
        .flags = .{},
    });
    try f.store.loadConfig();

    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "shipped work" } });
    try f.store.append(.{ .setState = .{ .id = work, .state = .done } });
    try f.run(&.{ "decision", "way A or way B?" });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.run(&.{ "rule", &d.text, "RULED: way A." });

    try f.run(&.{"archive"});
    const dec = try f.tmp.dir.readFileAlloc(io, "DECISIONS.md", alloc, .unlimited);
    defer alloc.free(dec);
    const chg = try f.tmp.dir.readFileAlloc(io, "CHANGELOG.md", alloc, .unlimited);
    defer alloc.free(chg);

    // Split on nature alone — neither task carries a tag, and none was needed.
    try testing.expect(std.mem.find(u8, dec, "way A or way B?") != null);
    try testing.expect(std.mem.find(u8, dec, "shipped work") == null);
    try testing.expect(std.mem.find(u8, chg, "shipped work") != null);
    try testing.expect(std.mem.find(u8, chg, "way A or way B?") == null);
}

test "list hides completed work by default; --all and --state reach it (01M2VPC6K)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const open_t = mintId();
    const done_t = mintId();
    const dropped_t = mintId();
    try f.store.append(.{ .add = .{ .id = open_t, .title = "still open" } });
    try f.store.append(.{ .add = .{ .id = done_t, .title = "finished" } });
    try f.store.append(.{ .setState = .{ .id = done_t, .state = .done } });
    try f.store.append(.{ .add = .{ .id = dropped_t, .title = "abandoned" } });
    try f.store.append(.{ .setState = .{ .id = dropped_t, .state = .dropped } });

    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "still open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "finished") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "abandoned") == null);

    // Asked for specifically, they are all still reachable — nothing became
    // invisible, only un-defaulted.
    try f.run(&.{ "list", "--state", "done" });
    try testing.expect(std.mem.find(u8, f.out.items, "finished") != null);
    try f.run(&.{ "list", "--all" });
    try testing.expect(std.mem.find(u8, f.out.items, "still open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "finished") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "abandoned") != null);

    // A RULED decision is `done`, so it leaves the default listing the same way
    // — which is the accumulation this ruling exists to prevent.
    try f.run(&.{ "decision", "way A or B?" });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.run(&.{ "list", "--decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "way A or B?") != null);
    try f.run(&.{ "rule", &d.text, "RULED: A." });
    try f.run(&.{ "list", "--decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "way A or B?") == null);
    try f.run(&.{ "list", "--decision", "--state", "done" });
    try testing.expect(std.mem.find(u8, f.out.items, "way A or B?") != null);
}

fn readTrackerFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !?[]u8 {
    return dir.readFileAlloc(io, name, alloc, .unlimited) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
}

test "compact stores the FINAL body (appendBody delta included); show prints it, --json carries it, --body emits it, all exit 2 (01M3YMBZP)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    const bare = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated", .body = "base body" } });
    try f.store.append(.{ .setBody = .{ .id = gone, .body = "rewritten body" } });
    try f.store.append(.{ .appendBody = .{ .id = gone, .text = "later append" } });
    try f.store.append(.{ .add = .{ .id = bare, .title = "no body at all" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = bare, .state = .dropped } });
    try f.run(&.{"compact"});
    try f.reopen();

    const want = "rewritten body\n\nlater append";
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "body:\n  rewritten body\n  \n  later append\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "(no body recorded)") == null);

    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "\"body\":\"rewritten body\\n\\nlater append\"") != null);

    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--body" }));
    try testing.expectEqualStrings(want ++ "\n", f.out.items);

    // A body-less task: a clear answer, null in json, EMPTY stdout for --body.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &bare.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "(no body recorded)") != null);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &bare.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "\"body\":null") != null);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &bare.text, "--body" }));
    try testing.expectEqual(@as(usize, 0), f.out.items.len);

    // One line per body, hand-rolled in the documented key order; none for the empty one.
    const bytes = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")).?;
    defer alloc.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "{\"id\":\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\n"));
    try testing.expect(std.mem.find(u8, bytes, &bare.text) == null);
}

test "an ordinary load never reads tombstone-bodies.jsonl; only show on a compacted id does (01M3YMBZP)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated", .body = "kept body" } });
    try f.store.append(.{ .add = .{ .id = live, .title = "live one", .body = "live body" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});

    // Garble the file too: load and every other verb must be indifferent to it.
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstone-bodies.jsonl", .data = "\xff\xfe not json\n{\n", .flags = .{} });
    try f.reopen();
    try testing.expectEqual(@as(usize, 0), f.store.bodies_file_reads);
    try f.run(&.{"list"});
    try f.run(&.{ "show", &live.text });
    try f.run(&.{"tombstones"});
    try f.run(&.{"render"});
    try testing.expectEqual(@as(usize, 0), f.store.bodies_file_reads);

    // The garbled file degrades to "no body recorded", not a failure.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "(no body recorded)") != null);
    try testing.expectEqual(@as(usize, 1), f.store.bodies_file_reads);
}

test "a REFUSED compact restores tombstone-bodies.jsonl byte-for-byte, and a first-ever one back to absent (01M3YMBZP)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const keep = mintId();
    const g1 = mintId();
    const g2 = mintId();
    try f.store.append(.{ .add = .{ .id = keep, .title = "Keep", .body = "keep's real body" } });
    try f.store.append(.{ .add = .{ .id = g1, .title = "Gone 1", .body = "first gone body" } });
    try f.store.append(.{ .setState = .{ .id = g1, .state = .archived } });

    // First-ever compact refused: the bodies file must go back to ABSENT.
    f.store.test_sabotage_body = .{ .id = keep, .replacement = "CORRUPTED" };
    try testing.expectEqual(@as(anyerror, error.CompactVerifyFailed), f.runExpectErr(&.{"compact"}));
    try testing.expect((try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")) == null);

    // A real compact establishes the file; the next, refused, one restores it.
    f.store.test_sabotage_body = null;
    try f.run(&.{"compact"});
    const before = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")).?;
    defer alloc.free(before);
    try testing.expect(std.mem.find(u8, before, "first gone body") != null);

    try f.reopen();
    try f.store.append(.{ .add = .{ .id = g2, .title = "Gone 2", .body = "second gone body" } });
    try f.store.append(.{ .setState = .{ .id = g2, .state = .archived } });
    f.store.test_sabotage_body = .{ .id = keep, .replacement = "CORRUPTED" };
    try testing.expectEqual(@as(anyerror, error.CompactVerifyFailed), f.runExpectErr(&.{"compact"}));
    const after = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")).?;
    defer alloc.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expect(std.mem.find(u8, after, "second gone body") == null);

    // The backup run dir carries the bodies file too.
    var backup = try f.tmp.dir.openDir(io, ".tracker/backup", .{ .iterate = true });
    defer backup.close(io);
    var it = backup.iterate();
    var found = false;
    while (try it.next(io)) |ent| {
        if (ent.kind != .directory) continue;
        var rd = try backup.openDir(io, ent.name, .{});
        defer rd.close(io);
        if (rd.access(io, "tombstone-bodies.jsonl", .{})) |_| {
            found = true;
        } else |_| {}
    }
    try testing.expect(found);
}

test "a compacted id is READ-ONLY: edit, append-body and state are refused and mint no ghost (01M3YMBZP)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated", .short = gone.text[0..9], .body = "kept body" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    const log_before = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/log.jsonl")).?;
    defer alloc.free(log_before);

    const spellings = [_][]const u8{ &gone.text, gone.text[0..9], gone.text[0..14] };
    for (spellings) |id| {
        try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "edit", id, "--append-body", "new prose" }));
        try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "edit", id, "--replace-body", "new prose" }));
        try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "edit", id, "--title", "x" }));
        try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "state", id, "open" }));
    }

    // Nothing was written, so no ghost node can exist, and the body is untouched.
    const log_after = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/log.jsonl")).?;
    defer alloc.free(log_after);
    try testing.expectEqualStrings(log_before, log_after);
    try f.reopen();
    try testing.expect(f.store.get(gone) == null);
    try testing.expectEqual(@as(usize, 0), f.store.ghost_tasks.items.len);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--body" }));
    try testing.expectEqualStrings("kept body\n", f.out.items);
}

test "tombstones --rebuild backfills BODIES from history: latest setBody is the base, later appends layer on, idempotent (01M3YMBZP)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "pre-index work", .body = "original" } });
    try f.store.append(.{ .appendBody = .{ .id = gone, .text = "lost to the rewrite" } });
    try f.store.append(.{ .setBody = .{ .id = gone, .body = "rewritten" } });
    try f.store.append(.{ .appendBody = .{ .id = gone, .text = "final note" } });
    try f.store.append(.{ .add = .{ .id = live, .title = "kept", .body = "live body" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "log before the compact");

    try f.run(&.{"compact"});
    // Pre-index (and pre-bodies) era: neither file exists.
    try f.tmp.dir.deleteFile(io, ".tracker/tombstones.jsonl");
    try f.tmp.dir.deleteFile(io, ".tracker/tombstone-bodies.jsonl");
    try f.reopen();
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", &gone.text }));

    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 body line(s) backfilled") != null);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &gone.text, "--body" }));
    try testing.expectEqualStrings("rewritten\n\nfinal note\n", f.out.items);
    // The live task never gets a body line.
    const bytes = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")).?;
    defer alloc.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, &live.text) == null);

    // Idempotent: nothing more to backfill, file unchanged.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 body line(s) backfilled") != null);
    const again = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")).?;
    defer alloc.free(again);
    try testing.expectEqualStrings(bytes, again);
}

// ------------------------------------------------- rule --by / provenance

fn mkDecision(f: *Fixture, title: []const u8) !Ulid {
    const d = mintId();
    try f.store.append(.{ .add = .{ .id = d, .title = title } });
    try f.store.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    return d;
}

/// `show --json` of `id`, parsed. Caller deinits.
fn showParsed(f: *Fixture, id: Ulid) !std.json.Parsed(std.json.Value) {
    try f.run(&.{ "show", &id.text, "--json" });
    return std.json.parseFromSlice(std.json.Value, f.alloc, f.out.items, .{});
}

test "rule --by: scott is stored and exposed; no --by reads as null (unknown), never an error; an ordinary task carries neither" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = try mkDecision(&f, "fork a");
    const b = try mkDecision(&f, "fork b");
    try f.run(&.{ "rule", &a.text, "RULED: yes", "--by", "scott" });
    try testing.expect(std.mem.find(u8, f.out.items, "(by scott)") != null);
    try f.run(&.{ "rule", &b.text, "RULED: yes, legacy path" });

    {
        const p = try showParsed(&f, a);
        defer p.deinit();
        try testing.expectEqualStrings("scott", p.value.object.get("ruled_by").?.string);
        try testing.expectEqual(@as(usize, 0), p.value.object.get("cites").?.array.items.len);
    }
    {
        const p = try showParsed(&f, b);
        defer p.deinit();
        try testing.expect(p.value.object.get("ruled_by").? == .null);
    }
    // Text face.
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "ruled by: scott") != null);
    try f.run(&.{ "show", &b.text });
    try testing.expect(std.mem.find(u8, f.out.items, "ruled by: (not recorded)") != null);

    // An open decision and an ordinary task do not grow the field.
    const open_d = try mkDecision(&f, "still open");
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "work" } });
    for ([_]Ulid{ open_d, work }) |id| {
        const p = try showParsed(&f, id);
        defer p.deinit();
        try testing.expect(p.value.object.get("ruled_by") == null);
    }
    // list rows carry it too (shared emitter).
    try f.run(&.{ "list", "--decision", "--all", "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"ruled_by\":\"scott\"") != null);
}

test "rule --by rec-bot: cites resolve to full ids, doc cites stay verbatim; ruling survives compact" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const base = try mkDecision(&f, "base ruling");
    try f.run(&.{ "rule", &base.text, "RULED: base", "--by", "scott" });
    const d = try mkDecision(&f, "rides on base");
    // A 10-char prefix is enough for resolve; the stored cite is the full id.
    try f.run(&.{ "rule", &d.text, "RULED: per base", "--by", "rec-bot", "--cites", base.text[0..10], "--cites", "issue-tracker.md#decisions" });

    {
        const p = try showParsed(&f, d);
        defer p.deinit();
        try testing.expectEqualStrings("rec-bot", p.value.object.get("ruled_by").?.string);
        const cites = p.value.object.get("cites").?.array.items;
        try testing.expectEqual(@as(usize, 2), cites.len);
        try testing.expectEqualStrings(&base.text, cites[0].string);
        try testing.expectEqualStrings("issue-tracker.md#decisions", cites[1].string);
    }

    try f.run(&.{"compact"});
    try f.reopen();
    const t = f.store.get(d).?;
    try testing.expectEqualStrings("rec-bot", t.ruled_by.?);
    try testing.expectEqual(@as(usize, 2), t.cites.len);
    try testing.expectEqualStrings(&base.text, t.cites[0]);
    // ...and a ruling with no `by` is still none after the snapshot rewrite.
    const e = try mkDecision(&f, "legacy");
    try f.run(&.{ "rule", &e.text, "RULED: legacy" });
    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expect(f.store.get(e).?.ruled_by == null);
}

test "rule --by: every malformed combination is refused BEFORE any write; the decision stays open" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const d = try mkDecision(&f, "fork");
    const open_other = try mkDecision(&f, "unruled cite target");
    const work = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "not a decision" } });
    const ruled = try mkDecision(&f, "ruled");
    try f.run(&.{ "rule", &ruled.text, "RULED", "--by", "scott" });

    const Bad = struct { argv: []const []const u8, want: anyerror, msg: []const u8 };
    const bad = [_]Bad{
        .{ .argv = &.{ "rule", &d.text, "x", "--by", "rec-bot" }, .want = error.UsageError, .msg = "needs at least one --cites" }, // rec-bot with nothing cited
        .{ .argv = &.{ "rule", &d.text, "x", "--by", "scott", "--cites", "a.md#b" }, .want = error.UsageError, .msg = "a `scott` ruling is the leaf" }, // scott is the leaf
        .{ .argv = &.{ "rule", &d.text, "x", "--cites", "a.md#b" }, .want = error.UsageError, .msg = "--cites needs --by rec-bot" }, // cites without by
        .{ .argv = &.{ "rule", &d.text, "x", "--by", "bob" }, .want = error.UsageError, .msg = "--by must be" }, // not a known author
        .{ .argv = &.{ "rule", &d.text, "x", "--by", "rec-bot", "--cites", &open_other.text }, .want = error.UsageError, .msg = "is not a RULED decision" }, // unruled decision
        .{ .argv = &.{ "rule", &d.text, "x", "--by", "rec-bot", "--cites", &work.text }, .want = error.UsageError, .msg = "is not a RULED decision" }, // not a decision
        .{ .argv = &.{ "rule", &d.text, "x", "--by", "rec-bot", "--cites", "01ZZZZZZZZZZ" }, .want = error.UsageError, .msg = "names no task" }, // unresolvable id
        .{ .argv = &.{ "rule", &d.text, "x", "--by" }, .want = error.MissingArgument, .msg = "--by needs a value" }, // flag with no value
    };
    for (bad) |case| {
        try testing.expectEqual(case.want, f.runExpectErr(case.argv));
        try testing.expect(std.mem.find(u8, f.out.items, case.msg) != null);
        const t = f.store.get(d).?;
        try testing.expectEqual(tracker.State.open, t.state);
        try testing.expect(t.ruled_by == null);
        try testing.expectEqualStrings("", t.body);
    }
    // POSITIVE twin: the same decision rules fine once the combination is valid.
    try f.run(&.{ "rule", &d.text, "x", "--by", "rec-bot", "--cites", &ruled.text });
    try testing.expectEqual(tracker.State.done, f.store.get(d).?.state);
    // Flags may precede the positionals.
    const d2 = try mkDecision(&f, "fork 2");
    try f.run(&.{ "rule", "--by", "scott", &d2.text, "y" });
    try testing.expectEqualStrings("scott", f.store.get(d2).?.ruled_by.?);
}

test "provenance: walks cites to a scott ruling or a doc; reports unknown, broken, empty and looping chains; --known hides unknown-by leaves at any depth, never a broken link" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // Nothing ruled yet: nothing to report, exit 0.
    try f.run(&.{"provenance"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);

    const scott = try mkDecision(&f, "SCOTT-LEAF");
    try f.run(&.{ "rule", &scott.text, "R", "--by", "scott" });
    const via_scott = try mkDecision(&f, "VIA-SCOTT");
    try f.run(&.{ "rule", &via_scott.text, "R", "--by", "rec-bot", "--cites", &scott.text });
    const via_doc = try mkDecision(&f, "VIA-DOC");
    try f.run(&.{ "rule", &via_doc.text, "R", "--by", "rec-bot", "--cites", "design.md#x" });
    const deep = try mkDecision(&f, "DEEP");
    try f.run(&.{ "rule", &deep.text, "R", "--by", "rec-bot", "--cites", &via_scott.text, "--cites", "d.md#y" });

    // Every one of those traces: still nothing, exit 0.
    try f.run(&.{"provenance"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
    try f.run(&.{ "provenance", &deep.text });
    try testing.expect(std.mem.find(u8, f.out.items, "traced:") != null);

    // Legacy (no by), and a rec-bot ruling resting on the legacy one.
    const legacy = try mkDecision(&f, "LEGACY");
    try f.run(&.{ "rule", &legacy.text, "R" });
    const on_legacy = try mkDecision(&f, "ON-LEGACY");
    try f.run(&.{ "rule", &on_legacy.text, "R", "--by", "rec-bot", "--cites", &scott.text, "--cites", &legacy.text });
    // A legacy leaf BESIDE a genuinely broken link: the break must win over
    // the unknown, at any position in the cites.
    const mixed_ghost = mintId();
    const cm = [_][]const u8{ &legacy.text, &mixed_ghost.text };
    const mixed = try mkDecision(&f, "MIXED-BREAK");
    try f.store.append(.{ .setRuling = .{ .id = mixed, .by = "rec-bot", .cites = &cm } });
    try f.store.append(.{ .setState = .{ .id = mixed, .state = .done } });
    // Hand-built events the CLI refuses to write: a rec-bot ruling citing
    // nothing, an unrecognized author, a two-ruling cite loop, a dangling cite.
    const nocite = try mkDecision(&f, "NO-CITES");
    try f.store.append(.{ .setRuling = .{ .id = nocite, .by = "rec-bot" } });
    try f.store.append(.{ .setState = .{ .id = nocite, .state = .done } });
    const stranger = try mkDecision(&f, "STRANGER");
    try f.store.append(.{ .setRuling = .{ .id = stranger, .by = "bob" } });
    try f.store.append(.{ .setState = .{ .id = stranger, .state = .done } });
    const l1 = try mkDecision(&f, "LOOP-1");
    const l2 = try mkDecision(&f, "LOOP-2");
    const c1 = [_][]const u8{&l2.text};
    const c2 = [_][]const u8{&l1.text};
    try f.store.append(.{ .setRuling = .{ .id = l1, .by = "rec-bot", .cites = &c1 } });
    try f.store.append(.{ .setRuling = .{ .id = l2, .by = "rec-bot", .cites = &c2 } });
    try f.store.append(.{ .setState = .{ .id = l1, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = l2, .state = .done } });
    const ghost = mintId();
    const cg = [_][]const u8{&ghost.text};
    const dangling = try mkDecision(&f, "DANGLING");
    try f.store.append(.{ .setRuling = .{ .id = dangling, .by = "rec-bot", .cites = &cg } });
    try f.store.append(.{ .setState = .{ .id = dangling, .state = .done } });

    const e = f.runExpectErr(&.{"provenance"});
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), e);
    const o = f.out.items;
    for ([_][]const u8{ "LEGACY", "ON-LEGACY", "MIXED-BREAK", "NO-CITES", "STRANGER", "LOOP-1", "LOOP-2", "DANGLING" }) |t|
        try testing.expect(std.mem.find(u8, o, t) != null);
    for ([_][]const u8{ "SCOTT-LEAF", "VIA-SCOTT", "VIA-DOC", "DEEP" }) |t|
        try testing.expect(std.mem.find(u8, o, t) == null);

    // --known drops every ruling whose only failure is an unrecorded `by`, at
    // any depth: the legacy ruling AND the one resting on it. Every genuinely
    // broken link stays, including one beside a legacy leaf.
    const e2 = f.runExpectErr(&.{ "provenance", "--known" });
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), e2);
    const o2 = f.out.items;
    try testing.expect(std.mem.find(u8, o2, "ON-LEGACY") == null);
    try testing.expect(std.mem.find(u8, o2, "  LEGACY") == null);
    for ([_][]const u8{ "MIXED-BREAK", "NO-CITES", "STRANGER", "LOOP-1", "LOOP-2", "DANGLING" }) |t|
        try testing.expect(std.mem.find(u8, o2, t) != null);
    // The mixed one reports the break, not the unknown.
    const mi = std.mem.find(u8, o2, "MIXED-BREAK").?;
    const mend = std.mem.findPos(u8, o2, mi, "\n    ").?;
    try testing.expect(std.mem.find(u8, o2[mend .. mend + 90], "not in the store") != null);

    // --json: machine-readable reasons.
    const e3 = f.runExpectErr(&.{ "provenance", "--json" });
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), e3);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer parsed.deinit();
    var seen_cycle = false;
    var seen_unknown = false;
    var seen_nocites = false;
    var seen_missing = false;
    for (parsed.value.array.items) |row| {
        try testing.expect(!row.object.get("traced").?.bool);
        const why = row.object.get("reason").?.string;
        if (std.mem.eql(u8, why, "cycle")) seen_cycle = true;
        if (std.mem.eql(u8, why, "unknown_by")) seen_unknown = true;
        if (std.mem.eql(u8, why, "no_cites")) seen_nocites = true;
        if (std.mem.eql(u8, why, "cite_missing")) seen_missing = true;
    }
    try testing.expect(seen_cycle and seen_unknown and seen_nocites and seen_missing);

    // Single-ruling form: exit follows that ruling's own verdict, --known or not.
    const e4 = f.runExpectErr(&.{ "provenance", &on_legacy.text });
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), e4);
    const e4b = f.runExpectErr(&.{ "provenance", &on_legacy.text, "--known" });
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), e4b);
    try f.run(&.{ "provenance", &via_scott.text, "--json" });
    const p5 = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p5.deinit();
    try testing.expect(p5.value.array.items[0].object.get("traced").?.bool);
}

test "rule --stamp: backfills by on a legacy ruling, writes provenance only, refuses everything else; --known then traces it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const legacy = try mkDecision(&f, "LEGACY");
    try f.run(&.{ "rule", &legacy.text, "the ruling", "--by", "scott" });
    const old = try mkDecision(&f, "OLD");
    try f.run(&.{ "rule", &old.text, "the old ruling" });
    const dep = try mkDecision(&f, "DEP");
    try f.run(&.{ "rule", &dep.text, "R", "--by", "rec-bot", "--cites", &old.text });

    // Before: OLD is unknown; DEP rests on it. Unfiltered both report.
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), f.runExpectErr(&.{"provenance"}));
    try testing.expect(std.mem.find(u8, f.out.items, "DEP") != null);

    const before = try showParsed(&f, old);
    defer before.deinit();
    const body_before = try alloc.dupe(u8, before.value.object.get("body").?.string);
    defer alloc.free(body_before);

    try f.run(&.{ "rule", "--stamp", &old.text, "--by", "scott" });
    const after = try showParsed(&f, old);
    defer after.deinit();
    try testing.expectEqualStrings("scott", after.value.object.get("ruled_by").?.string);
    try testing.expectEqualStrings(body_before, after.value.object.get("body").?.string);
    try testing.expectEqualStrings("done", after.value.object.get("state").?.string);

    // Positive: the whole chain now traces.
    try f.run(&.{"provenance"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);

    // Negative: a recorded by is never rewritten (even to the same value).
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &old.text, "--by", "scott" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &legacy.text, "--by", "rec-bot", "--cites", "d.md#x" }));
    // Not ruled, not a decision, no --by, text given, bad by.
    const open_d = try mkDecision(&f, "OPEN");
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &open_d.text, "--by", "scott" }));
    const plain = mintId();
    try f.store.append(.{ .add = .{ .id = plain, .title = "PLAIN" } });
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &plain.text, "--by", "scott" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &open_d.text }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &open_d.text, "text", "--by", "scott" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &open_d.text, "--by", "bob" }));
    // The open decision was left open and unstamped by every refusal.
    const od = try showParsed(&f, open_d);
    defer od.deinit();
    try testing.expectEqualStrings("open", od.value.object.get("state").?.string);
}

test "provenance: an open decision is not a ruling -- unlisted in the sweep, reported when asked about directly" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const open_d = try mkDecision(&f, "OPEN-FORK");
    try f.run(&.{"provenance"});
    try testing.expect(std.mem.find(u8, f.out.items, "OPEN-FORK") == null);
    const e = f.runExpectErr(&.{ "provenance", &open_d.text });
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), e);
    try testing.expect(std.mem.find(u8, f.out.items, "not a ruled decision") != null);
}

// --------------------------------------------- archive --landed: a landing entry; --gate/--gate-at are removed

test "archive landed: with no gate on record a run heads the entry `landed at <sha>`; nothing done writes no entry" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    f.store.config.archive_out = "CL.md";

    // Negative: nothing done -> no entry, no file.
    try f.run(&.{ "archive", "--landed", "18a2af4dc" });
    try testing.expect(std.mem.find(u8, f.out.items, "(no done tasks to archive)") != null);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "CL.md", .{}));

    // Positive: one done task -> archived under a landing heading, no gate wording.
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "merged item" } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .done } });
    try f.run(&.{ "archive", "--landed", "18a2af4dc" });
    try testing.expectEqual(tracker.State.archived, f.store.get(t).?.state);
    const d = try f.tmp.dir.readFileAlloc(io, "CL.md", alloc, .unlimited);
    defer alloc.free(d);
    try testing.expect(std.mem.find(u8, d, " — landed at 18a2af4dc\n\n- merged item") != null);
    try testing.expect(std.mem.find(u8, d, "swept") == null);
}

test "archive landed: a non-sha is refused with nothing flipped" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "held item" } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .done } });
    f.store.config.archive_out = "CL.md";

    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "archive", "--landed", "main" }));
    try testing.expectEqual(tracker.State.done, f.store.get(t).?.state);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "CL.md", .{}));
}

test "archive: --gate and --gate-at are refused with a --landed pointer, not as unknown flags; nothing flips" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "held item" } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .done } });
    f.store.config.archive_out = "CL.md";

    const old = [_][]const []const u8{
        &.{ "archive", "--gate", "18a2af4dc", "--gate-at", "2999-01-01" },
        &.{ "archive", "--gate-at", "2999-01-01" },
        &.{ "archive", "--gate", "18a2af4dc" },
        &.{ "archive", "--landed", "18a2af4dc", "--gate", "18a2af4dc" },
        &.{ "archive", "--dry-run", "--gate-at", "2999-01-01" },
        &.{ "archive", "--gate=18a2af4dc" },
        &.{ "archive", "--gate-at=2999-01-01" },
    };
    for (old) |argv| {
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(argv));
        try testing.expect(std.mem.find(u8, f.out.items, "--landed") != null);
        try testing.expect(std.mem.find(u8, f.out.items, "was removed") != null);
        try testing.expect(std.mem.find(u8, f.out.items, "unknown flag") == null);
    }
    try testing.expectEqual(tracker.State.done, f.store.get(t).?.state);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "CL.md", .{}));

    // Negative control: a genuinely unknown flag is still an unknown flag.
    try testing.expectEqual(@as(anyerror, error.UnknownFlag), f.runExpectErr(&.{ "archive", "--gaet" }));
    try testing.expect(std.mem.find(u8, f.out.items, "was removed") == null);

    // Help no longer advertises the gate flags.
    try f.run(&.{ "archive", "--help" });
    try testing.expect(std.mem.find(u8, f.out.items, "--gate <sha>") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "--landed <sha>") != null);
}

test "archive: a stale archive.require_gate warns that it is ignored, the run proceeds, and config unset clears it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"archive\": { \"out\": \"CL.md\", \"require_gate\": true } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(f.store.config_stale_require_gate);
    var w: std.ArrayList(u8) = .empty;
    defer w.deinit(alloc);
    try cli.appendLoadWarnings(alloc, f.store, &w);
    try testing.expect(std.mem.find(u8, w.items, "archive.require_gate") != null);
    try testing.expect(std.mem.find(u8, w.items, "ignored") != null);
    try testing.expect(std.mem.find(u8, w.items, "trk config unset archive.require_gate") != null);

    // The key refuses nothing: a bare archive run goes ahead.
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "queued item" } });
    try f.store.append(.{ .setState = .{ .id = t, .state = .done } });
    try f.run(&.{"archive"});
    try testing.expectEqual(tracker.State.archived, f.store.get(t).?.state);
    const cl = try f.tmp.dir.readFileAlloc(io, "CL.md", alloc, .unlimited);
    defer alloc.free(cl);
    try testing.expect(std.mem.find(u8, cl, "- queued item") != null);
    try testing.expect(std.mem.find(u8, cl, "landed") == null);
    try testing.expect(std.mem.startsWith(u8, cl, "## "));
    try testing.expect(cl[13] == '\n'); // plain `## YYYY-MM-DD`, nothing after the date
    var w1: std.ArrayList(u8) = .empty;
    defer w1.deinit(alloc);
    try cli.appendLoadWarnings(alloc, f.store, &w1);
    try testing.expect(std.mem.find(u8, w1.items, "archive.require_gate") != null);

    // Unsetting it clears the warning.
    try f.run(&.{ "config", "unset", "archive.require_gate" });
    try f.store.loadConfig();
    try testing.expect(!f.store.config_stale_require_gate);
    var w2: std.ArrayList(u8) = .empty;
    defer w2.deinit(alloc);
    try cli.appendLoadWarnings(alloc, f.store, &w2);
    try testing.expect(std.mem.find(u8, w2.items, "require_gate") == null);
    const d = try sub.readFileAlloc(io, "config.json", alloc, .unlimited);
    defer alloc.free(d);
    try testing.expect(std.mem.find(u8, d, "\"out\": \"CL.md\"") != null);
}

// --------------------------------------------- config set/unset: the sanctioned config edit

test "editConfig: unset removes one key and keeps the rest in order; an absent key is no change" {
    const alloc = testing.allocator;
    const src =
        \\{ "render": { "out": "docs/TODO.md", "brief": true },
        \\  "archive": { "out": "docs/CHANGELOG.md", "decisions_out": "docs/DECISIONS.md", "require_gate": true } }
    ;
    const e = try tracker.store.editConfig(alloc, src, "archive.require_gate", null);
    defer alloc.free(e.text);
    try testing.expect(e.changed);
    try testing.expect(std.mem.find(u8, e.text, "require_gate") == null);
    const out_at = std.mem.find(u8, e.text, "\"out\": \"docs/CHANGELOG.md\"").?;
    const dec_at = std.mem.find(u8, e.text, "\"decisions_out\": \"docs/DECISIONS.md\"").?;
    try testing.expect(out_at < dec_at);
    try testing.expect(std.mem.find(u8, e.text, "\"brief\": true") != null);

    const again = try tracker.store.editConfig(alloc, e.text, "archive.require_gate", null);
    defer alloc.free(again.text);
    try testing.expect(!again.changed);
    const gone = try tracker.store.editConfig(alloc, e.text, "nosuch.section.key", null);
    defer alloc.free(gone.text);
    try testing.expect(!gone.changed);
}

test "editConfig: set creates parents and replaces values; bad keys, values and shapes are refused" {
    const alloc = testing.allocator;
    const e = try tracker.store.editConfig(alloc, null, "archive.require_gate", "false");
    defer alloc.free(e.text);
    try testing.expect(e.changed);
    try testing.expectEqualStrings("{\n  \"archive\": {\n    \"require_gate\": false\n  }\n}\n", e.text);
    const s = try tracker.store.editConfig(alloc, e.text, "archive.out", "\"CL.md\"");
    defer alloc.free(s.text);
    try testing.expect(std.mem.find(u8, s.text, "\"out\": \"CL.md\"") != null);

    try testing.expectError(error.BadConfigKey, tracker.store.editConfig(alloc, null, "archive..out", "1"));
    try testing.expectError(error.BadConfigKey, tracker.store.editConfig(alloc, null, "", "1"));
    try testing.expectError(error.BadConfigValue, tracker.store.editConfig(alloc, null, "archive.out", "CL.md"));
    try testing.expectError(error.ConfigMalformed, tracker.store.editConfig(alloc, "[1]", "a", "1"));
    try testing.expectError(error.ConfigMalformed, tracker.store.editConfig(alloc, "{ broken", "a", "1"));
    try testing.expectError(error.ConfigKeyNotObject, tracker.store.editConfig(alloc, "{\"archive\": 3}", "archive.out", "1"));
}

test "config verb: unset rewrites the file, the store reloads it; a malformed value leaves it byte-identical" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"archive\": { \"out\": \"CL.md\", \"decisions_out\": \"D.md\" } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expectEqualStrings("D.md", f.store.config.decisions_out.?);

    try f.run(&.{ "config", "unset", "archive.decisions_out" });
    try testing.expect(f.store.config.decisions_out == null);
    const d = try sub.readFileAlloc(io, "config.json", alloc, .unlimited);
    defer alloc.free(d);
    try testing.expect(std.mem.find(u8, d, "decisions_out") == null);
    try testing.expect(std.mem.find(u8, d, "\"out\": \"CL.md\"") != null);

    try f.run(&.{ "config", "unset", "archive.decisions_out" });
    try testing.expect(std.mem.find(u8, f.out.items, "is not set") != null);

    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "config", "set", "archive.out", "CL.md" }));
    const d2 = try sub.readFileAlloc(io, "config.json", alloc, .unlimited);
    defer alloc.free(d2);
    try testing.expectEqualStrings(d, d2);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "config", "set", "archive.out" }));
}

test "loadConfig: the stale-key flag is set for archive.require_gate of any value, and only then" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    const cases = [_]struct { data: []const u8, stale: bool }{
        .{ .data = "{ \"archive\": { \"require_gate\": true } }", .stale = true },
        .{ .data = "{ \"archive\": { \"require_gate\": false } }", .stale = true },
        .{ .data = "{ \"archive\": { \"out\": \"CL.md\" } }", .stale = false },
        .{ .data = "{}", .stale = false },
    };
    for (cases) |c| {
        try sub.writeFile(io, .{ .sub_path = "config.json", .data = c.data, .flags = .{} });
        try f.store.loadConfig();
        try testing.expectEqual(c.stale, f.store.config_stale_require_gate);
    }
}

test "render --brief: one summary line per task, no body and no <details>; --full and the default keep the full form" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const with = mintId();
    const heading = mintId();
    const bare = mintId();
    try f.store.append(.{ .add = .{ .id = with, .title = "Bodied task", .body = "lead sentence of the body\n\nsecond para SECRETTAIL\n" } });
    try f.store.append(.{ .add = .{ .id = heading, .title = "Heading body", .body = "# not a heading <b>\nmore" } });
    try f.store.append(.{ .add = .{ .id = bare, .title = "Bare task" } });

    // Brief: the lead line appears, the tail and the disclosure do not, and a
    // heading-shaped or `<`-bearing first line is neutralised.
    try f.run(&.{ "render", "--brief" });
    try testing.expect(std.mem.find(u8, f.out.items, "Brief form:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Bodied task\n  lead sentence of the body\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "SECRETTAIL") == null);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out.items, "<details>"));
    try testing.expect(std.mem.find(u8, f.out.items, "\n  \\# not a heading &lt;b>\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Bare task\n\n") != null);

    // The paired positive: the default render still carries the tail.
    try f.run(&.{"render"});
    try testing.expect(std.mem.find(u8, f.out.items, "SECRETTAIL") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Brief form:") == null);

    // Config render.brief makes brief the default; --full overrides it.
    f.store.config.render_brief = true;
    try f.run(&.{"render"});
    try testing.expect(std.mem.find(u8, f.out.items, "SECRETTAIL") == null);
    try f.run(&.{ "render", "--full" });
    try testing.expect(std.mem.find(u8, f.out.items, "SECRETTAIL") != null);
}

/// "word " repeated `n` times, comptime.
fn wordRep(comptime n: usize) *const [5 * n]u8 {
    const buf: [n][5]u8 = @splat("word ".*);
    return @ptrCast(&buf);
}

test "render --brief caps a long summary at a word boundary with an ellipsis" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const long = wordRep(60);
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "Long", .body = long } });
    try f.run(&.{ "render", "--brief" });
    try testing.expect(std.mem.find(u8, f.out.items, "word…\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, wordRep(30)) == null);
}

test "loadConfig: render.brief — true is true; absent, null and a wrong type are false" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    var sub = try f.tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);

    try testing.expect(!f.store.config.render_brief);
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"render\": { \"out\": \"X.md\", \"brief\": true } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(f.store.config.render_brief);
    try testing.expectEqualStrings("X.md", f.store.config.render_out.?);
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"render\": { \"brief\": \"true\" } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(!f.store.config.render_brief);
    try sub.writeFile(io, .{ .sub_path = "config.json", .data = "{ \"render\": { \"brief\": null } }", .flags = .{} });
    try f.store.loadConfig();
    try testing.expect(!f.store.config.render_brief);
}

test "render --brief escapes exactly the summaries that would open a block, and leaves inline markup alone" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    // body first line -> expected summary line (2-space bullet indent).
    const cases = [_][2][]const u8{
        .{ "```zig", "  \\```zig\n" },
        .{ "~~~", "  \\~~~\n" },
        .{ "1. first step", "  1\\. first step\n" },
        .{ "12) twelfth", "  12\\) twelfth\n" },
        .{ "## heading", "  \\## heading\n" },
        .{ "- item", "  \\- item\n" },
        .{ "* item", "  \\* item\n" },
        .{ "> quote", "  \\> quote\n" },
        .{ "===", "  \\===\n" },
        .{ "--", "  \\--\n" },
        .{ "_ _ _", "  \\_ _ _\n" },
        // Not block starts: inline markup must survive unescaped.
        .{ "**Bold:** lead", "  **Bold:** lead\n" },
        .{ "`trk show` prints it", "  `trk show` prints it\n" },
        .{ "```x``` inline", "  ```x``` inline\n" },
        .{ "#hashtag here", "  #hashtag here\n" },
        .{ "--flag is new", "  --flag is new\n" },
        .{ "2026 was the year", "  2026 was the year\n" },
        .{ "3.5x faster", "  3.5x faster\n" },
        .{ "_emphasis_ first", "  _emphasis_ first\n" },
    };
    for (cases) |c| try f.store.append(.{ .add = .{ .id = mintId(), .title = "T", .body = c[0] } });
    try f.run(&.{ "render", "--brief" });
    for (cases) |c| {
        if (std.mem.find(u8, f.out.items, c[1]) == null) {
            std.debug.print("missing summary for {s}: want {s}\n{s}\n", .{ c[0], c[1], f.out.items });
            return error.TestUnexpectedResult;
        }
    }
}

test "render --brief: a fence-opening arc body cannot swallow the arc's members" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const m = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc", .body = "```\ncode\n```" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = m, .title = "Member" } });
    try f.store.append(.{ .in = .{ .task = m, .arc = arc, .seq = 0 } });
    try f.run(&.{ "render", "--brief" });
    // Document-level (no indent) and escaped, so no fence opens before the bullet.
    try testing.expect(std.mem.find(u8, f.out.items, ")\n\\```\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Member") != null);
}

test "list/next/show --json: an arc root carries \"arc\":true, a plain task does not" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const root = mintId();
    const plain = mintId();
    try f.store.append(.{ .add = .{ .id = root, .title = "Arc root" } });
    try f.store.append(.{ .add = .{ .id = plain, .title = "plain work" } });
    try f.run(&.{ "arc", &root.text });

    // list and next share one row writer; a memberless (drained) root surfaces in next.
    for ([_][]const u8{ "list", "next" }) |verb| {
        try f.run(&.{ verb, "--json" });
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer parsed.deinit();
        var saw_root = false;
        var saw_plain = false;
        for (parsed.value.array.items) |row| {
            const id = row.object.get("id").?.string;
            if (std.mem.eql(u8, id, &root.text)) {
                saw_root = true;
                try testing.expect(row.object.get("arc").?.bool);
            } else if (std.mem.eql(u8, id, &plain.text)) {
                saw_plain = true;
                try testing.expect(row.object.get("arc") == null);
            }
        }
        try testing.expect(saw_root and saw_plain);
    }

    // show --json is the second row writer.
    try f.run(&.{ "show", &root.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"arc\":true") != null);
    try f.run(&.{ "show", &plain.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"arc\"") == null);
}

test "exitCodeFor: request errors 1, compacted 2, cannot-operate 3" {
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(error.NoSuchId));
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(error.StaleRulings));
    try testing.expectEqual(cli.ExitCode.compacted, cli.exitCodeFor(error.CompactedId));
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.OutOfMemory));
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.WriteFailed));
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.GitLogFailed));
    // compact's self-verify catching its own rewrite is trk failing, not a check
    // result: a clean message, but exit 3.
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.CompactVerifyFailed));
    try testing.expect(cli.hasCleanMessage(error.CompactVerifyFailed));
    // A write that found the log changed under it (01M8NWABF): clean message, exit 3.
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.LogChanged));
    try testing.expect(cli.hasCleanMessage(error.LogChanged));
    // The whole declared set maps to 3 and, being CLI errors, carries a clean message.
    for (cli.unavailable_errors) |e| {
        try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(e));
        try testing.expect(cli.hasCleanMessage(e));
    }
    // A store-load failure (any non-CLI error out of Store.load) is 3, not 1.
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.FileNotFound));
    try testing.expect(cli.hasCleanMessage(error.NoSuchId));
    try testing.expect(!cli.hasCleanMessage(error.OutOfMemory));
    try testing.expectEqual(@as(u8, 3), @backingInt(cli.ExitCode.unavailable));
}

// ------------------------------------- compacted decisions keep their ruling

/// A ruled, archived decision (cites `doc#sec`), plus an ordinary archived
/// task, plus a live task — then `compact`. Returns the decision's id.
fn compactedRuledDecision(f: *Fixture) !Ulid {
    const d = try mkDecision(f, "which wire format");
    try f.store.append(.{ .setRuling = .{ .id = d, .by = "rec-bot", .cites = &.{"design.md#wire"} } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .archived } });
    const plain = mintId();
    try f.store.append(.{ .add = .{ .id = plain, .title = "ordinary graduated" } });
    try f.store.append(.{ .setState = .{ .id = plain, .state = .archived } });
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "still live" } });
    try f.run(&.{"compact"});
    try f.reopen();
    return d;
}

test "compact: a ruled decision's tombstone keeps decision/ruled_by/cites; show and list --decision --all print them (01M8NRG4R, 01M6RFY2E)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const d = try compactedRuledDecision(&f);

    const line = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstones.jsonl")).?;
    defer alloc.free(line);
    try testing.expect(std.mem.find(u8, line, "\"decision\":true,\"ruled_by\":\"rec-bot\",\"cites\":[\"design.md#wire\"]") != null);
    // The ordinary tombstone's line carries none of the three keys.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"decision\":true"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"ruled_by\""));

    const tb = f.store.lookupTombstone(&d.text).one;
    try testing.expect(tb.isDecision());
    try testing.expectEqualStrings("rec-bot", tb.ruled_by.?);
    try testing.expectEqualStrings("design.md#wire", tb.cites[0]);

    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &d.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "\"decision\":true,\"ruled_by\":\"rec-bot\",\"cites\":[\"design.md#wire\"]") != null);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &d.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "ruled by:  rec-bot") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "cites:     design.md#wire") != null);

    // list --decision --all: the compacted decision appears, with its ruling.
    try f.run(&.{ "list", "--decision", "--all", "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"compacted\":true") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"ruled_by\":\"rec-bot\"") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "ordinary graduated") == null);
    try f.run(&.{ "list", "--decision", "--state", "archived" });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted: ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "(ruled by rec-bot)") != null);
    // PAIR: plain `list --decision` (open by default) and plain `list --all`
    // never show it.
    try f.run(&.{ "list", "--decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "which wire format") == null);
    try f.run(&.{ "list", "--all" });
    try testing.expect(std.mem.find(u8, f.out.items, "which wire format") == null);
}

test "tombstones: an old-format line without the ruling fields still decodes (absent = unknown)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const old = mintId();
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"old\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"src\":\"compact\",\"ts\":5}}\n", .{&old.text});
    try f.tmp.dir.createDirPath(io, ".tracker");
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = line.items });
    try f.reopen();
    const tb = f.store.lookupTombstone(&old.text).one;
    try testing.expect(!tb.isDecision());
    try testing.expect(tb.ruled_by == null);
    try testing.expectEqual(@as(usize, 0), tb.cites.len);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &old.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "ruled_by") == null);
}

test "tombstones --rebuild backfills decision/ruled_by/cites onto a pre-existing compact record, grafting only those fields (01M8NRG4R)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const d = try mkDecision(&f, "pre-field decision");
    try f.store.append(.{ .setRuling = .{ .id = d, .by = "scott", .cites = &.{} } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "log before compact");

    try f.run(&.{"compact"});
    // Rewrite the record as an OLD-format compact line (no ruling fields).
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"pre-field decision\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"src\":\"compact\",\"ts\":777}}\n", .{&d.text});
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = line.items });
    try f.reopen();
    try testing.expect(!f.store.lookupTombstone(&d.text).one.isDecision());

    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 existing record(s) upgraded") != null);
    const tb = f.store.lookupTombstone(&d.text).one;
    try testing.expect(tb.isDecision());
    try testing.expectEqualStrings("scott", tb.ruled_by.?);
    // Authoritative compact fields untouched.
    try testing.expectEqual(tracker.store.Tombstone.Src.compact, tb.src);
    try testing.expectEqual(@as(i64, 777), tb.ts);
    // Idempotent.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 existing record(s) upgraded") != null);
}

// ----------------------------------------------------------- --count / --kind (01M8NS98R)

fn jsonLen(f: *Fixture, args: []const []const u8) !usize {
    try f.run(args);
    var parsed = try std.json.parseFromSlice(std.json.Value, f.alloc, f.out.items, .{});
    defer parsed.deinit();
    return parsed.value.array.items.len;
}

fn countOf(f: *Fixture, args: []const []const u8) !usize {
    try f.run(args);
    try testing.expect(f.out.items.len > 1 and f.out.items[f.out.items.len - 1] == '\n');
    return std.fmt.parseInt(usize, f.out.items[0 .. f.out.items.len - 1], 10);
}

test "list --kind: each value includes one row and excludes another; --count equals the --json length and ignores --limit" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const root = mintId();
    const nested = mintId();
    const t1 = mintId();
    const t2 = mintId();
    try f.store.append(.{ .add = .{ .id = root, .title = "root arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = root, .declared = true } });
    try f.store.append(.{ .add = .{ .id = nested, .title = "nested arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = nested, .declared = true } });
    try f.store.append(.{ .in = .{ .task = nested, .arc = root, .seq = 0 } });
    try f.store.append(.{ .add = .{ .id = t1, .title = "member task" } });
    try f.store.append(.{ .in = .{ .task = t1, .arc = root, .seq = 1 } });
    try f.store.append(.{ .add = .{ .id = t2, .title = "loose task" } });
    const d = try mkDecision(&f, "open fork");

    try f.run(&.{ "list", "--kind", "task" });
    try testing.expect(std.mem.find(u8, f.out.items, "member task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "loose task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "open fork") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "root arc") == null);
    try f.run(&.{ "list", "--kind", "decision" });
    try testing.expect(std.mem.find(u8, f.out.items, "open fork") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "loose task") == null);
    try f.run(&.{ "list", "--kind", "arc" });
    try testing.expect(std.mem.find(u8, f.out.items, "root arc") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "nested arc") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "loose task") == null);

    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "list", "--kind", "task", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--kind", "decision", "--count" }));
    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "list", "--kind", "arc", "--count" }));
    // Repeated and comma-separated spellings agree.
    try testing.expectEqual(@as(usize, 3), try countOf(&f, &.{ "list", "--state", "open", "--kind", "task,decision", "--count" }));
    try testing.expectEqual(@as(usize, 3), try countOf(&f, &.{ "list", "--kind", "task", "--kind", "decision", "--count" }));
    // Target query 1 equals the --json listing; --limit does not shrink it.
    try testing.expectEqual(try jsonLen(&f, &.{ "list", "--state", "open", "--kind", "task,decision", "--json" }), try countOf(&f, &.{ "list", "--state", "open", "--kind", "task,decision", "--count", "--limit", "1" }));
    // Target query 2: arc roots (list --arc includes the root itself, plus the nested one) are excluded; the member and the arc's decision counted.
    try f.store.append(.{ .in = .{ .task = d, .arc = root, .seq = 2 } });
    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "list", "--arc", &root.text, "--kind", "task,decision", "--count" }));
    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "list", "--arc", &root.text, "--kind", "arc", "--count" }));
    try f.run(&.{ "list", "--state", "open", "--kind", "task,decision", "--count", "--json" });
    try testing.expectEqualStrings("3\n", f.out.items);
    try f.run(&.{ "list", "--kind", "task", "--tag", "nonesuch", "--count" });
    try testing.expectEqualStrings("0\n", f.out.items);

    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--kind", "bogus" }));
}

test "list --count counts compacted rows as --json lists them; a tombstone is a decision if flagged, else a task" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    _ = try compactedRuledDecision(&f);
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--decision", "--all", "--count" }));
    try testing.expectEqual(try jsonLen(&f, &.{ "list", "--all", "--kind", "task", "--json" }), try countOf(&f, &.{ "list", "--all", "--kind", "task", "--count" }));
    try testing.expectEqual(try jsonLen(&f, &.{ "list", "--decision", "--all", "--kind", "decision", "--json" }), try countOf(&f, &.{ "list", "--decision", "--all", "--kind", "decision", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--decision", "--all", "--kind", "task", "--count" }));
}

test "next --count: bare N on stdout even when decisions are withheld; the note goes to stderr; --kind filters the frontier" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const work = mintId();
    const free = mintId();
    try f.store.append(.{ .add = .{ .id = work, .title = "blocked work" } });
    try f.store.append(.{ .add = .{ .id = free, .title = "free work" } });
    try f.run(&.{ "decision", "which way?", "--from", &work.text, "--blocks", &work.text });

    try f.run(&.{ "next", "--count" });
    try testing.expectEqualStrings("1\n", f.out.items);
    try testing.expect(std.mem.find(u8, f.warn.items, "withheld") != null);
    try f.run(&.{ "next", "--count", "--limit", "0" });
    try testing.expectEqualStrings("1\n", f.out.items);
    try f.run(&.{ "next", "--count", "--json" });
    try testing.expectEqualStrings("1\n", f.out.items);
    try testing.expectEqual(@as(usize, 0), f.warn.items.len);
    try testing.expectEqual(try jsonLen(&f, &.{ "next", "--json" }), try countOf(&f, &.{ "next", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "next", "--kind", "task", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "next", "--kind", "arc", "--count" }));
    // A kind set including `decision` is an error pointing at `list`, never a 0.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--kind", "task,decision", "--count" }));
    try testing.expect(std.mem.find(u8, f.out.items, "trk list --decision --state open") != null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--kind", "decision" }));
}

// ----------------------------------------------------------- log --since / --op, stale --json

test "trk log --since: inclusive at the boundary; one ms earlier is out; date and epoch forms agree" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t0: i64 = 1577836800000; // 2020-01-01T00:00:00Z
    const a = mintId();
    const b = mintId();
    const c = mintId();
    // `Store.append` restamps ts, so write the log lines by hand.
    try f.store.append(.{ .add = .{ .id = a, .title = "seed" } });
    const lines = try alloc.print(
        \\{{"op":"add","id":"{s}","title":"before","ts":{d}}}
        \\{{"op":"add","id":"{s}","title":"exactly","ts":{d}}}
        \\{{"op":"add","id":"{s}","title":"after","ts":{d}}}
        \\
    , .{ a.text, t0 - 1, b.text, t0, c.text, t0 + 1 });
    defer alloc.free(lines);
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/log.jsonl", .data = lines });

    try f.run(&.{ "log", "--since", "2020-01-01" });
    try testing.expect(std.mem.find(u8, f.out.items, "before") == null); // t0-1: out
    try testing.expect(std.mem.find(u8, f.out.items, "exactly") != null); // t0: IN (inclusive)
    try testing.expect(std.mem.find(u8, f.out.items, "after") != null);

    try f.run(&.{ "log", "--since", "1577836800001" });
    try testing.expect(std.mem.find(u8, f.out.items, "exactly") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "after") != null);

    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "log", "--since", "yesterday" }));
    try testing.expectEqual(cli.CliError.MissingArgument, f.runExpectErr(&.{ "log", "--since" }));
}

test "trk log --op: includes matching ops, excludes the rest, repeats as OR, refuses unknown with a near miss" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Task A" } });
    try f.store.append(.{ .setState = .{ .id = a, .state = .done } });
    try f.store.append(.{ .setPriority = .{ .id = a, .priority = 3 } });

    try f.run(&.{ "log", "--op", "setState" });
    try testing.expect(std.mem.find(u8, f.out.items, "state -> done") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "add:") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "priority") == null);

    try f.run(&.{ "log", "--op", "add", "--op", "setPriority" });
    try testing.expect(std.mem.find(u8, f.out.items, "add:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "priority -> 3") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "state ->") == null);

    // Combined with --since: the intersection.
    try f.run(&.{ "log", "--op", "setState", "--since", "2999-01-01" });
    try testing.expect(std.mem.find(u8, f.out.items, "no events") != null);

    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "log", "--op", "setStat" }));
    try testing.expect(std.mem.find(u8, f.out.items, "did you mean 'setState'") != null);
}

test "trk stale --json: rows carry short, state and every citing commit with in_subject; text form unchanged" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const cited = mintId();
    const body_only = mintId();
    try f.store.append(.{ .add = .{ .id = cited, .title = "orphaned close" } });
    try f.store.append(.{ .add = .{ .id = body_only, .title = "body cited only" } });

    var sb1: [ulid.len]u8 = undefined;
    const short1 = try alloc.dupe(u8, try f.c.shortId(cited, &sb1));
    defer alloc.free(short1);
    var sb2: [ulid.len]u8 = undefined;
    const short2 = try alloc.dupe(u8, try f.c.shortId(body_only, &sb2));
    defer alloc.free(short2);

    try support.gitInit(alloc, f.tmp.dir);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", "unrelated" });
    const m1 = try alloc.print("feat({s}): the \"fix\"", .{short1});
    defer alloc.free(m1);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", m1 });
    const m2 = try alloc.print("notes\n\nmentions {s} in the body only", .{short1});
    defer alloc.free(m2);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", m2 });
    const m3 = try alloc.print("other\n\nsee {s}", .{short2});
    defer alloc.free(m3);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", m3 });

    // Text form: only the subject-cited task; the body-only one stays absent.
    try f.run(&.{"stale"});
    try testing.expect(std.mem.find(u8, f.out.items, "1 open or claimed task(s)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "body cited only") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "orphaned close") != null);

    try f.run(&.{ "stale", "--json" });
    const J = struct {
        id: []const u8,
        short: []const u8,
        state: []const u8,
        commits: []const struct { sha: []const u8, subject: []const u8, in_subject: bool },
    };
    const parsed = try std.json.parseFromSlice([]const J, alloc, f.out.items, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.len);
    var row = parsed.value[0];
    var body_row = parsed.value[1];
    if (!std.mem.eql(u8, row.id, &cited.text)) std.mem.swap(J, &row, &body_row);
    try testing.expectEqualStrings(&cited.text, row.id);
    // The body-only task is a --json row with in_subject:false and nothing else.
    try testing.expectEqualStrings(&body_only.text, body_row.id);
    try testing.expectEqual(@as(usize, 1), body_row.commits.len);
    try testing.expect(!body_row.commits[0].in_subject);
    try testing.expectEqualStrings(short1, row.short);
    try testing.expectEqualStrings("open", row.state);
    try testing.expectEqual(@as(usize, 2), row.commits.len);
    // Newest first: the body-only mention, then the subject citation.
    try testing.expect(!row.commits[0].in_subject);
    try testing.expectEqualStrings("notes", row.commits[0].subject);
    try testing.expect(row.commits[1].in_subject);
    try testing.expectEqualStrings(m1, row.commits[1].subject);
    try testing.expectEqual(@as(usize, 40), row.commits[1].sha.len);

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "stale", "--jsn" }));
}

test "trk stale --json: nothing cited prints an empty array" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "never mentioned" } });
    try support.gitInit(alloc, f.tmp.dir);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", "unrelated" });
    try f.run(&.{ "stale", "--json" });
    try testing.expectEqualStrings("[]\n", f.out.items);
}

// ------------------------------------------------------------------ version

fn expectJsonStrArray(want: []const []const u8, got: []const std.json.Value) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, 0..) |w, i| try testing.expectEqualStrings(w, got[i].string);
}

test "version --json lists every dispatched verb, its flags and subcommands, from the table" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    f.c.read_only = true; // a read verb: TRK_READONLY must not refuse it

    try f.run(&.{ "version", "--json" });
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    // Both fields come from build options; neither may be the stale-literal
    // spelling of the old `built` key.
    try testing.expect(o.get("built") == null);
    try testing.expect(o.get("committed") != null);
    try testing.expect(o.get("commit") != null);

    const verbs = o.get("verbs").?.array.items;
    const flags = o.get("flags").?.object;
    const subs = o.get("subcommands").?.object;
    try testing.expectEqual(cli.Cli.verbs.len, verbs.len);
    try testing.expectEqual(cli.Cli.verbs.len, flags.count());
    var with_subs: usize = 0;
    for (cli.Cli.verbs, 0..) |v, i| {
        try testing.expectEqualStrings(v.name, verbs[i].string);
        try expectJsonStrArray(v.flags, flags.get(v.name).?.array.items);
        if (v.subcommands.len != 0) {
            with_subs += 1;
            try expectJsonStrArray(v.subcommands, subs.get(v.name).?.array.items);
        } else try testing.expect(subs.get(v.name) == null);
    }
    try testing.expectEqual(with_subs, subs.count());
    // Callers test for these: a flag that postdates the old binary, and `config set`.
    try testing.expect(blk: {
        for (flags.get("provenance").?.array.items) |x| if (std.mem.eql(u8, x.string, "--known")) break :blk true;
        break :blk false;
    });
    try testing.expect(blk: {
        for (subs.get("config").?.array.items) |x| if (std.mem.eql(u8, x.string, "set")) break :blk true;
        break :blk false;
    });
}

test "every mutating subcommand is a declared subcommand" {
    for (cli.Cli.verbs) |v| for (v.mutating_subcommands) |m| {
        try testing.expect(blk: {
            for (v.subcommands) |sc| if (std.mem.eql(u8, sc, m)) break :blk true;
            break :blk false;
        });
    };
}

test "version text form, and bad arguments are refused" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try f.run(&.{"version"});
    try testing.expect(std.mem.startsWith(u8, f.out.items, "trk "));
    try testing.expect(std.mem.find(u8, f.out.items, "verbs: init add") != null);

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "version", "--jsn" }));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "version", "extra" }));
}

/// Run `args` through the store-free path (no store behind the Cli at all).
fn storeFree(out: *std.ArrayList(u8), read_only: bool, args: []const []const u8) cli.Error!void {
    out.clearRetainingCapacity();
    return cli.Cli.runStoreFree(testing.allocator, io, out, read_only, args);
}

test "store-free verbs: isStoreFree names only version and its --version alias" {
    try testing.expect(cli.Cli.isStoreFree(&.{"version"}));
    try testing.expect(cli.Cli.isStoreFree(&.{ "--version", "--jsn" }));
    try testing.expect(!cli.Cli.isStoreFree(&.{"list"}));
    try testing.expect(!cli.Cli.isStoreFree(&.{"--help"}));
    try testing.expect(!cli.Cli.isStoreFree(&.{}));
}

test "store-free path: alias, help, flag errors, read-only, all without a store" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // The alias answers exactly what the verb does.
    try storeFree(&out, false, &.{"version"});
    const verb_text = try testing.allocator.dupe(u8, out.items);
    defer testing.allocator.free(verb_text);
    try storeFree(&out, false, &.{"--version"});
    try testing.expectEqualStrings(verb_text, out.items);
    try storeFree(&out, false, &.{ "--version", "--json" });
    try testing.expect(std.mem.startsWith(u8, out.items, "{\"commit\":"));

    // Help routes to the verb's help, for the verb and for the alias.
    try storeFree(&out, false, &.{ "version", "--help" });
    try testing.expect(std.mem.startsWith(u8, out.items, "trk version"));
    try storeFree(&out, false, &.{ "--version", "-h" });
    try testing.expect(std.mem.startsWith(u8, out.items, "trk version"));

    // Flag and usage errors are the verb's own, on either spelling.
    try testing.expectEqual(cli.CliError.UnknownFlag, storeFree(&out, false, &.{ "version", "--jsn" }));
    try testing.expect(std.mem.find(u8, out.items, "did you mean '--json'") != null);
    try testing.expectEqual(cli.CliError.UnknownFlag, storeFree(&out, false, &.{ "--version", "--jsn" }));
    try testing.expectEqual(cli.CliError.UsageError, storeFree(&out, false, &.{ "--version", "extra" }));

    // TRK_READONLY (read_only) does not refuse a read verb.
    try storeFree(&out, true, &.{ "version", "--json" });
    try testing.expect(std.mem.startsWith(u8, out.items, "{\"commit\":"));
}

test "store-free path ignores a broken store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");
    try tmp.dir.writeFile(io, .{ .sub_path = ".tracker/log.jsonl", .data = "{{{ not json\n\x00\xff garbage\n" });
    // The store dir exists and is garbage; the store-free path below is handed
    // no store or dir at all, so it cannot depend on it.
    var broken = Store.open(testing.allocator, io, tmp.dir);
    defer broken.deinit();
    broken.load() catch {};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try storeFree(&out, false, &.{"version"});
    try testing.expect(std.mem.startsWith(u8, out.items, "trk "));
    try storeFree(&out, false, &.{ "version", "--help" });
    try testing.expect(std.mem.startsWith(u8, out.items, "trk version"));
    try testing.expectEqual(cli.CliError.UnknownFlag, storeFree(&out, false, &.{ "version", "--jsn" }));
}

test "parseTimeArg: refuses impossible calendar dates and sec=60, handles leap years" {
    try testing.expectEqual(@as(?i64, 946684800000), cli.parseTimeArg("2000-01-01"));
    try testing.expectEqual(@as(?i64, 946684800000), cli.parseTimeArg("2000-01-01T00:00:00Z"));
    try testing.expectEqual(@as(?i64, 1792398553155), cli.parseTimeArg("1792398553155"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2000"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2000-13-01"));
    // Feb 31 / Apr 31 / non-leap Feb 29 refused; leap Feb 29 (incl. 2000, a /400 year) accepted.
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2020-02-31"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2021-04-31"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2021-02-29"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("1900-02-29"));
    try testing.expect(cli.parseTimeArg("2020-02-29") != null);
    try testing.expect(cli.parseTimeArg("2000-02-29") != null);
    try testing.expect(cli.parseTimeArg("2021-01-31") != null);
    // Signs and `_` are not digits.
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2020-01-01T-1:00:00"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2020-+1-01"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("20_0-01-01"));
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("-001-01-01"));
    // Seconds are 0-59.
    try testing.expectEqual(@as(?i64, null), cli.parseTimeArg("2020-01-01T00:00:60"));
    try testing.expect(cli.parseTimeArg("2020-01-01T23:59:59") != null);
}

test "trk log --since: ts-0 events (snapshot/legacy) are excluded with a stderr count; stdout and --json stay clean" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "Task A" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "Task B" } });
    try f.store.append(.{ .setState = .{ .id = b, .state = .done } });
    try f.run(&.{"compact"});

    // Every snapshot `add` is a ts-0 line; a non-open state keeps its real
    // transition ts (`Task.state_ts`), so B's setState is NOT excluded.
    try f.run(&.{ "log", "--since", "2020-01-01" });
    try testing.expect(std.mem.find(u8, f.out.items, "Task A") == null);
    try testing.expect(std.mem.find(u8, f.warn.items, "carry no timestamp and were excluded") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "in git") != null);

    try f.run(&.{ "log", "--since", "2020-01-01", "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"op\":\"add\"") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"op\":\"setState\"") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "excluded") != null);

    // Without --since nothing is excluded: no warning, events shown.
    try f.run(&.{"log"});
    try testing.expect(std.mem.find(u8, f.out.items, "Task A") != null);
    try testing.expectEqual(@as(usize, 0), f.warn.items.len);
}

test "trk log: --op and --since intersect, and --limit applies last" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t0: i64 = 1577836800000;
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "seed" } }); // creates .tracker/
    const lines = try alloc.print(
        \\{{"op":"add","id":"{s}","title":"old add","ts":{d}}}
        \\{{"op":"setState","id":"{s}","state":"done","ts":{d}}}
        \\{{"op":"add","id":"{s}","title":"new add 1","ts":{d}}}
        \\{{"op":"setState","id":"{s}","state":"blocked","ts":{d}}}
        \\{{"op":"add","id":"{s}","title":"new add 2","ts":{d}}}
        \\
    , .{ a.text, t0 - 10, a.text, t0 - 5, b.text, t0 + 1, a.text, t0 + 2, b.text, t0 + 3 });
    defer alloc.free(lines);
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/log.jsonl", .data = lines });

    // since keeps the three newest; op=add drops the setState among them.
    try f.run(&.{ "log", "--since", "2020-01-01", "--op", "add" });
    try testing.expect(std.mem.find(u8, f.out.items, "old add") == null); // dropped by since
    try testing.expect(std.mem.find(u8, f.out.items, "new add 1") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "new add 2") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "blocked") == null); // dropped by op
    try testing.expect(std.mem.find(u8, f.out.items, "state -> done") == null);

    // limit 1 takes the newest of the FILTERED set, not of the whole log.
    try f.run(&.{ "log", "--since", "2020-01-01", "--op", "add", "--limit", "1" });
    try testing.expect(std.mem.find(u8, f.out.items, "new add 2") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "new add 1") == null);
    try f.run(&.{ "log", "--op", "setState", "--limit", "1" });
    try testing.expect(std.mem.find(u8, f.out.items, "blocked") != null); // newest setState, though not the log's last event

    // Unknown op with nothing close lists the valid ops.
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "log", "--op", "zzzzzzzzzzzzzz" }));
    try testing.expect(std.mem.find(u8, f.out.items, "valid ops:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "setRuling") != null);
}

test "trk stale: a ref name carrying the id is not a citation, even with log.decorate on" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "decorated only" } });
    var sb: [ulid.len]u8 = undefined;
    const short = try alloc.dupe(u8, try f.c.shortId(a, &sb));
    defer alloc.free(short);

    try support.gitInit(alloc, f.tmp.dir);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "config", "log.decorate", "short" });
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", "unrelated" });
    const br = try alloc.print("fix-{s}", .{short});
    defer alloc.free(br);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "branch", br });

    try f.run(&.{"stale"});
    try testing.expect(std.mem.find(u8, f.out.items, "nothing") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "decorated only") == null);
    try f.run(&.{ "stale", "--json" });
    try testing.expectEqualStrings("[]\n", f.out.items);
}

test "trk stale --json: one commit citing in subject AND body is one entry (in_subject true); full ids match" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "both parts" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "full id cited" } });
    var sb: [ulid.len]u8 = undefined;
    const short = try alloc.dupe(u8, try f.c.shortId(a, &sb));
    defer alloc.free(short);

    try support.gitInit(alloc, f.tmp.dir);
    const m1 = try alloc.print("feat({s}): subject\n\nbody repeats {s} again", .{ short, short });
    defer alloc.free(m1);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", m1 });
    const m2 = try alloc.print("land {s}", .{b.text});
    defer alloc.free(m2);
    try support.runGit(alloc, f.tmp.dir, &.{ "git", "commit", "--allow-empty", "-m", m2 });

    try f.run(&.{ "stale", "--json" });
    const J = struct {
        id: []const u8,
        short: []const u8,
        state: []const u8,
        commits: []const struct { sha: []const u8, subject: []const u8, in_subject: bool },
    };
    const parsed = try std.json.parseFromSlice([]const J, alloc, f.out.items, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.len);
    for (parsed.value) |row| {
        try testing.expectEqual(@as(usize, 1), row.commits.len);
        try testing.expect(row.commits[0].in_subject);
    }
    // Text form lists both (each has a subject citation).
    try f.run(&.{"stale"});
    try testing.expect(std.mem.find(u8, f.out.items, "2 open or claimed task(s)") != null);
}

// ----------------------------------------------------------- compacted cites / stamp (01M5V39A5, 01M8NV484)

/// A compacted, archived, declared decision ruled WITHOUT a `by` (the legacy
/// shape `rule --stamp` exists for), plus a compacted DROPPED decision and a
/// compacted ordinary task. Returns {legacy, dropped, plain}.
fn compactedTrio(f: *Fixture) ![3]Ulid {
    const legacy = try mkDecision(f, "legacy fork");
    try f.run(&.{ "rule", &legacy.text, "the old ruling" });
    try f.store.append(.{ .setState = .{ .id = legacy, .state = .archived } });
    const dropped = try mkDecision(f, "abandoned fork");
    try f.store.append(.{ .setState = .{ .id = dropped, .state = .dropped } });
    const plain = mintId();
    try f.store.append(.{ .add = .{ .id = plain, .title = "ordinary graduated" } });
    try f.store.append(.{ .setState = .{ .id = plain, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    return .{ legacy, dropped, plain };
}

test "rule --cites accepts a compacted RULED decision and provenance walks through it; dropped, non-decision and unknown are refused by name (01M5V39A5)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const ruled = try compactedRuledDecision(&f); // rec-bot + doc cite, archived
    const trio = try compactedTrio(&f);

    // Positive: a closure resting on the compacted ruling.
    const x = try mkDecision(&f, "closure");
    try f.run(&.{ "rule", &x.text, "R", "--by", "rec-bot", "--cites", &ruled.text });
    const shown = try showParsed(&f, x);
    defer shown.deinit();
    try testing.expectEqualStrings(&ruled.text, shown.value.object.get("cites").?.array.items[0].string);
    // The compacted link is rec-bot citing a doc: the chain traces.
    try f.run(&.{ "provenance", &x.text });
    try testing.expect(std.mem.find(u8, f.out.items, "traced") != null);

    // A compacted leaf with no recorded `by` is UNKNOWN, named with its tombstone.
    const y = try mkDecision(&f, "rests on legacy");
    try f.run(&.{ "rule", &y.text, "R", "--by", "rec-bot", "--cites", &trio[0].text });
    try testing.expectEqual(@as(anyerror, error.UntracedRulings), f.runExpectErr(&.{ "provenance", &y.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "compacted \"legacy fork\"") != null);

    // Negatives, each naming its reason.
    const z = try mkDecision(&f, "refused");
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", &z.text, "R", "--by", "rec-bot", "--cites", &trio[1].text }));
    try testing.expect(std.mem.find(u8, f.out.items, "DROPPED") != null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", &z.text, "R", "--by", "rec-bot", "--cites", &trio[2].text }));
    try testing.expect(std.mem.find(u8, f.out.items, "not a declared decision") != null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", &z.text, "R", "--by", "rec-bot", "--cites", "01ZZZZZZZZZZZZZZZZZZZZZZZZ" }));
    try testing.expect(std.mem.find(u8, f.out.items, "names no task, live or compacted") != null);
    // None of the refusals closed it.
    const zs = try showParsed(&f, z);
    defer zs.deinit();
    try testing.expectEqualStrings("open", zs.value.object.get("state").?.string);
}

test "rule --stamp on a compacted decision appends a tombstone-amend: folded into show/list, refuses a set by, survives compact and --rebuild, no bodies, READONLY refuses (01M8NV484)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    // `tombstones --rebuild` reads git history: the fixture's own repo, never whatever repo encloses the build cache.
    try support.gitInit(alloc, f.tmp.dir);
    const trio = try compactedTrio(&f);
    const legacy = trio[0];

    // Negatives first: dropped, non-decision, bad by, TRK_READONLY.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &trio[1].text, "--by", "scott" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &trio[2].text, "--by", "scott" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &legacy.text, "--by", "rec-bot" }));
    f.c.read_only = true;
    try testing.expectEqual(@as(anyerror, error.ReadOnly), f.runExpectErr(&.{ "rule", "--stamp", &legacy.text, "--by", "scott" }));
    try testing.expect(std.mem.find(u8, f.out.items, "TRK_READONLY") != null);
    f.c.read_only = false;
    const untouched = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstones.jsonl")).?;
    defer alloc.free(untouched);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, untouched, "tombstone-amend"));

    // Positive.
    try f.run(&.{ "rule", "--stamp", &legacy.text, "--by", "scott" });
    try f.reopen();
    try testing.expectEqualStrings("scott", f.store.lookupTombstone(&legacy.text).one.ruled_by.?);
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &legacy.text, "--json" }));
    try testing.expect(std.mem.find(u8, f.out.items, "\"ruled_by\":\"scott\"") != null);
    try f.run(&.{ "list", "--decision", "--all", "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"ruled_by\":\"scott\"") != null);
    // A set `by` is never rewritten.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &legacy.text, "--by", "scott" }));

    // Survives a later compact and a --rebuild: exactly one amend line, still folded.
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "more" } });
    try f.store.append(.{ .setState = .{ .id = live, .state = .dropped } });
    try f.run(&.{"compact"});
    try f.run(&.{ "tombstones", "--rebuild" });
    try f.reopen();
    const after = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstones.jsonl")).?;
    defer alloc.free(after);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "\"op\":\"tombstone-amend\""));
    try testing.expectEqualStrings("scott", f.store.lookupTombstone(&legacy.text).one.ruled_by.?);
    // The amend line carries no body.
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, after, "the old ruling"));
}

test "tombstone-amend folds commutatively: order, duplicates and an own ruled_by do not change the result (01M8NV484)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    var tomb: std.ArrayList(u8) = .empty;
    defer tomb.deinit(alloc);
    try tomb.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"a\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"decision\":true,\"src\":\"compact\",\"ts\":5}}\n", .{&a.text});
    // b already has its own ruled_by: an amend must not displace it.
    try tomb.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"b\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"decision\":true,\"ruled_by\":\"scott\",\"src\":\"compact\",\"ts\":5}}\n", .{&b.text});
    var am: std.ArrayList(u8) = .empty;
    defer am.deinit(alloc);
    try am.print(alloc, "{{\"op\":\"tombstone-amend\",\"id\":\"{s}\",\"ruled_by\":\"rec-bot\",\"cites\":[\"d.md#x\"],\"ts\":20}}\n", .{&a.text});
    try am.print(alloc, "{{\"op\":\"tombstone-amend\",\"id\":\"{s}\",\"ruled_by\":\"scott\",\"ts\":10}}\n", .{&a.text});
    try am.print(alloc, "{{\"op\":\"tombstone-amend\",\"id\":\"{s}\",\"ruled_by\":\"scott\",\"ts\":10}}\n", .{&a.text});
    try am.print(alloc, "{{\"op\":\"tombstone-amend\",\"id\":\"{s}\",\"ruled_by\":\"rec-bot\",\"cites\":[\"d.md#x\"],\"ts\":9}}\n", .{&b.text});

    try f.tmp.dir.createDirPath(io, ".tracker");
    // Amends BEFORE the tombstones, then after: same fold.
    inline for (.{ true, false }) |amends_first| {
        const data = if (amends_first)
            try std.mem.concat(alloc, u8, &.{ am.items, tomb.items })
        else
            try std.mem.concat(alloc, u8, &.{ tomb.items, am.items });
        defer alloc.free(data);
        try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = data });
        try f.reopen();
        const ta = f.store.lookupTombstone(&a.text).one;
        try testing.expectEqualStrings("scott", ta.ruled_by.?); // earliest ts wins
        try testing.expectEqual(@as(usize, 0), ta.cites.len);
        try testing.expectEqualStrings("scott", f.store.lookupTombstone(&b.text).one.ruled_by.?);
        // The losing rec-bot amend is surfaced, not silently dropped; the
        // identical duplicate and the amend on b's own record are not conflicts.
        try testing.expectEqual(@as(usize, 1), f.store.amend_conflicts.items.len);
        try testing.expectEqualStrings("rec-bot", f.store.amend_conflicts.items[0].dropped);
        try testing.expectEqualStrings("scott", f.store.amend_conflicts.items[0].kept);
        var w: std.ArrayList(u8) = .empty;
        defer w.deinit(alloc);
        try cli.appendLoadWarnings(alloc, f.store, &w);
        try testing.expect(std.mem.find(u8, w.items, "conflicting tombstone-amend") != null);
    }
    // An amend for a non-decision tombstone is ignored.
    const c = mintId();
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    try plain.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"c\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"src\":\"compact\",\"ts\":5}}\n{{\"op\":\"tombstone-amend\",\"id\":\"{s}\",\"ruled_by\":\"scott\",\"ts\":1}}\n", .{ &c.text, &c.text });
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = plain.items });
    try f.reopen();
    try testing.expect(f.store.lookupTombstone(&c.text).one.ruled_by == null);
}

test "an amend never blocks --rebuild from recovering the real ruling: own beats amend, one amend line stays (01M8NV484)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const d = try mkDecision(&f, "pre-field decision");
    try f.store.append(.{ .setRuling = .{ .id = d, .by = "rec-bot", .cites = &.{"design.md#x"} } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .archived } });

    try support.gitInit(alloc, f.tmp.dir);
    try support.gitCommitLog(alloc, f.tmp.dir, "log before compact");
    try f.run(&.{"compact"});

    // A decision record with NO ruled_by (the amend-eligible shape).
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"pre-field decision\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"decision\":true,\"src\":\"compact\",\"ts\":777}}\n", .{&d.text});
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = line.items });
    try f.reopen();

    try f.run(&.{ "rule", "--stamp", &d.text, "--by", "scott" });
    try f.reopen();
    try testing.expectEqualStrings("scott", f.store.lookupTombstone(&d.text).one.ruled_by.?);

    // Negative arm of the bug: before the fix this said "already complete".
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "1 existing record(s) upgraded") != null);
    try f.reopen();
    const tb = f.store.lookupTombstone(&d.text).one;
    try testing.expectEqualStrings("rec-bot", tb.ruled_by.?);
    try testing.expect(!tb.ruled_by_amended);
    try testing.expectEqualStrings("design.md#x", tb.cites[0]);
    // The amend line is still there exactly once and was not baked in.
    const after = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstones.jsonl")).?;
    defer alloc.free(after);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "\"op\":\"tombstone-amend\""));
    // Idempotent afterwards.
    try f.run(&.{ "tombstones", "--rebuild" });
    try testing.expect(std.mem.find(u8, f.out.items, "0 existing record(s) upgraded") != null);
}

test "compacted decision status: absent field is UNKNOWN and says so; compact writes it explicitly; amend ignores a dropped record (01M5V39A5, 01M8NV484)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const trio = try compactedTrio(&f);
    const line = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstones.jsonl")).?;
    defer alloc.free(line);
    // The non-decision compact record says so explicitly (known false).
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"decision\":false"));
    try testing.expect(f.store.lookupTombstone(&trio[2].text).one.decision != .unknown);

    // A legacy record with no `decision` key: unknown, with the rebuild hint.
    const old = mintId();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"legacy\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"src\":\"compact\",\"ts\":5}}\n", .{&old.text});
    // A dropped decision with an amend: the fold ignores it.
    try data.print(alloc, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"dropped\",\"reason\":\"dropped\",\"arcs\":[],\"raised\":[],\"decision\":true,\"src\":\"compact\",\"ts\":5}}\n{{\"op\":\"tombstone-amend\",\"id\":\"{s}\",\"ruled_by\":\"scott\",\"ts\":1}}\n", .{ &trio[1].text, &trio[1].text });
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = data.items });
    try f.reopen();
    try testing.expect(f.store.lookupTombstone(&trio[1].text).one.ruled_by == null);

    const z = try mkDecision(&f, "citer");
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", &z.text, "R", "--by", "rec-bot", "--cites", &old.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "decision status unknown") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "tombstones --rebuild") != null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", "--stamp", &old.text, "--by", "scott" }));
    try testing.expect(std.mem.find(u8, f.out.items, "decision status unknown") != null);
}

test "search scope: --in title misses a body-only hit, --in body finds it, bad --in is a usage error (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "alpha job", .body = "mentions the zebra deep inside", .tags = &.{"stripes"} } });
    try f.store.append(.{ .add = .{ .id = b, .title = "zebra crossing", .body = "plain" } });

    try f.run(&.{ "list", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "zebra crossing") != null);
    try f.run(&.{ "list", "--in", "title", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "zebra crossing") != null);
    try f.run(&.{ "list", "--in", "body", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "zebra crossing") == null);
    // Repeatable and comma-separated forms; tags scope.
    try f.run(&.{ "list", "--in", "tags", "--in", "title", "stripes" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") != null);
    try f.run(&.{ "list", "--in", "title,body", "stripes" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") == null);
    // --not-word is scoped by --in too: a body-only hit does not drop under --in title.
    try f.run(&.{ "list", "--in", "title", "job", "--not-word", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") != null);
    try f.run(&.{ "list", "--in", "title,body", "job", "--not-word", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") == null);
    // next honours the same flags.
    try f.run(&.{ "next", "--in", "title", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") == null);
    try f.run(&.{ "next", "--in", "body", "zebra" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha job") != null);

    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--in", "titel", "zebra" }));
    try testing.expect(std.mem.find(u8, f.out.items, "not a field") != null);
}

test "search --any ORs the terms, default ANDs (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "only apple" } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "only pear" } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "neither" } });

    try f.run(&.{ "list", "apple", "pear" });
    try testing.expectEqualStrings("(no matching tasks)\n", f.out.items);
    try f.run(&.{ "list", "--any", "apple", "pear" });
    try testing.expect(std.mem.find(u8, f.out.items, "only apple") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "only pear") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "neither") == null);
    try f.run(&.{ "next", "--any", "apple", "pear" });
    try testing.expect(std.mem.find(u8, f.out.items, "only apple") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "only pear") != null);
    try f.run(&.{ "list", "--any", "--count", "apple", "pear" });
    try testing.expectEqualStrings("2\n", f.out.items);
}

test "a compacted body hit lists under --all, not by default; the bodies file is read only then (01M6RFY2C, 01M3YMBZP)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const gone = mintId();
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated thing", .body = "the quokka clause" } });
    try f.store.append(.{ .add = .{ .id = live, .title = "live thing", .body = "other" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();

    // No terms, or no compacted scope: the file is never read.
    try f.run(&.{"list"});
    try f.run(&.{ "list", "--all" });
    try f.run(&.{ "list", "quokka" });
    try f.run(&.{ "list", "--state", "open", "quokka" });
    try f.run(&.{ "list", "--all", "--in", "title", "quokka" });
    try testing.expectEqual(@as(usize, 0), f.store.bodies_file_reads);
    try f.run(&.{ "list", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") == null);

    try f.run(&.{ "list", "--all", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted:") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") != null);
    try testing.expectEqual(@as(usize, 1), f.store.bodies_file_reads);
    // Scope still bites: title-only does not see the body hit.
    try f.run(&.{ "list", "--all", "--in", "title", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") == null);
    // --state archived reaches it too; tags never match a compacted row.
    try f.run(&.{ "list", "--state", "archived", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") != null);
    try f.run(&.{ "list", "--all", "--in", "tags", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") == null);
    // json carries the compacted flag and a body snippet.
    try f.run(&.{ "list", "--all", "--json", "--snippet", "3", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"compacted\":true") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "{\"field\":\"body\",\"text\":\"") != null);
}

test "--snippet: excerpts, ellipses, UTF-8 boundaries, json shape, usage error without terms (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{
        .id = mintId(),
        .title = "snippet host",
        .body = "\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9 needle \xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9",
    } });

    try f.run(&.{ "list", "--snippet", "3", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "    body: \u{2026}") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "needle") != null);
    try testing.expect(std.mem.endsWith(u8, f.out.items, "\u{2026}\n"));
    try testing.expect(std.unicode.utf8ValidateSlice(f.out.items));
    // Title does not match, so only one excerpt line.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "    body:"));
    try testing.expect(std.mem.find(u8, f.out.items, "    title:") == null);

    // Radius covering everything: no ellipsis at all.
    try f.run(&.{ "list", "--snippet", "100", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "\u{2026}") == null);

    // Title match gets its own line too, one per field.
    try f.run(&.{ "list", "--snippet", "2", "--any", "host", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "    title: ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "    body: ") != null);

    // json shape.
    try f.run(&.{ "list", "--json", "--snippet", "3", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"snippets\":[{\"field\":\"body\",\"text\":\"\u{2026}") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(f.out.items));
    // No --snippet, no snippets key.
    try f.run(&.{ "list", "--json", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "snippets") == null);
    // next too.
    try f.run(&.{ "next", "--json", "--snippet", "3", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"snippets\":[") != null);

    // No terms (only a --not-word) is a usage error.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--snippet", "3" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--snippet") != null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--snippet", "3", "--not-word", "x" }));
}

test "--snippet counts characters, cuts on codepoints, and collapses whitespace before cutting (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    // Two-byte characters on both sides: a byte-radius cut lands mid-codepoint
    // on both. Exactly 3 characters either side, whitespace runs counting once.
    try f.store.append(.{ .add = .{
        .id = mintId(),
        .title = "host",
        .body = "\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9  \n needle \n\n \xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9",
    } });
    try f.run(&.{ "list", "--snippet", "3", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "    body: \u{2026}\xc3\xa9\xc3\xa9 needle \xc3\xa9\xc3\xa9\u{2026}\n") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(f.out.items));
    // An odd radius too (a different byte phase), still valid and symmetric.
    try f.run(&.{ "list", "--snippet", "2", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "    body: \u{2026}\xc3\xa9 needle \xc3\xa9\u{2026}\n") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(f.out.items));
    try f.run(&.{ "list", "--snippet", "0", "needle" });
    try testing.expect(std.mem.find(u8, f.out.items, "    body: \u{2026}needle\u{2026}\n") != null);
}

test "empty/blank terms and orphan --in/--any/--snippet are usage errors (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "t" } });
    const cases = [_][]const []const u8{
        &.{ "list", "--word", "" },
        &.{ "list", "  " },
        &.{ "next", "--word", "" },
        &.{ "list", "--not-word", "" },
        &.{ "list", "--any" },
        &.{ "next", "--any" },
        &.{ "list", "--in", "title" },
        &.{ "next", "--snippet", "2" },
    };
    for (cases) |c| try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(c));
    // Positive arms: the same flags with a term are fine.
    try f.run(&.{ "list", "--any", "t" });
    try f.run(&.{ "list", "--in", "title", "t" });
    // `--in` with only a --not-word is a working query: it scopes the exclusion.
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "plain", .body = "has wip inside" } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "wip title" } });
    try f.run(&.{ "list", "--in", "title", "--not-word", "wip" });
    try testing.expect(std.mem.find(u8, f.out.items, "plain") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "wip title") == null);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--any", "--not-word", "x" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--snippet", "2", "--not-word", "x" }));
}

const CompactedBodyFx = struct {
    gone: Ulid,
    arc: Ulid,
};

fn setupCompacted(f: *Fixture) !CompactedBodyFx {
    const arc = mintId();
    const gone = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "Ship v2" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated thing", .body = "the quokka clause" } });
    try f.store.append(.{ .in = .{ .task = gone, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    return .{ .gone = gone, .arc = arc };
}

test "compacted body search: --count, --arc footer, --not-word and the candidate prefilter (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const fx = try setupCompacted(&f);

    // --count counts the body-only hit (and not under --in title).
    try f.run(&.{ "list", "--all", "--count", "quokka" });
    try testing.expectEqualStrings("1\n", f.out.items);
    try f.run(&.{ "list", "--all", "--count", "--in", "title", "quokka" });
    try testing.expectEqualStrings("0\n", f.out.items);

    // The --arc footer counts it under a body-matching term only.
    try f.run(&.{ "list", "--arc", &fx.arc.text, "--all", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "+1 compacted member(s) not shown") != null);
    try f.run(&.{ "list", "--arc", &fx.arc.text, "--all", "--in", "title", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "compacted member(s)") == null);

    // --not-word against a compacted body drops it; --in title leaves it.
    try f.run(&.{ "list", "--all", "graduated", "--not-word", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") == null);
    try f.run(&.{ "list", "--all", "graduated", "--not-word", "wombat" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") != null);
    try f.run(&.{ "list", "--all", "--in", "title", "graduated", "--not-word", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") != null);

    // Prefilter: when no compacted row survives the other filters, the file is
    // not opened at all (this row is no decision; --tag drops tombstones).
    const before = f.store.bodies_file_reads;
    try f.run(&.{ "list", "--all", "--decision", "quokka" });
    try f.run(&.{ "list", "--all", "--tag", "x", "quokka" });
    try f.run(&.{ "list", "--state", "dropped", "quokka" });
    try testing.expectEqual(before, f.store.bodies_file_reads);
}

test "show and list agree on which body line wins for an id (01M6RFY2C)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const fx = try setupCompacted(&f);

    // Append a later line for the same id, spelled lowercase: both readers
    // canonicalize through the one id predicate, so it is the same id and wins.
    const old = (try readTrackerFile(alloc, f.tmp.dir, ".tracker/tombstone-bodies.jsonl")).?;
    defer alloc.free(old);
    var lower: [26]u8 = undefined;
    _ = std.ascii.lowerString(&lower, &fx.gone.text);
    const joined = try alloc.print("{s}{{\"id\":\"{s}\",\"body\":\"the wombat clause\"}}\n", .{ old, &lower });
    defer alloc.free(joined);
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstone-bodies.jsonl", .data = joined, .flags = .{} });

    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", &fx.gone.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "wombat") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "quokka") == null);

    try f.run(&.{ "list", "--all", "wombat" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") != null);
    try f.run(&.{ "list", "--all", "quokka" });
    try testing.expect(std.mem.find(u8, f.out.items, "graduated thing") == null);
}

// ----------------------------------- effective priority + lint (01M79YH0G)

fn addPrio(f: *Fixture, title: []const u8, prio: i32) !Ulid {
    const id = mintId();
    try f.store.append(.{ .add = .{ .id = id, .title = title } });
    if (prio != 0) try f.store.append(.{ .setPriority = .{ .id = id, .priority = prio } });
    return id;
}

test "effective priority: a three-node chain lifts transitively; show and --json name the origin" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const a = try addPrio(&f, "top", 2);
    const b = try addPrio(&f, "middle", 0); // unset
    const c = try addPrio(&f, "bottom", 442);
    try f.store.append(.{ .dep = .{ .from = a, .to = b } });
    try f.store.append(.{ .dep = .{ .from = b, .to = c } });

    var eff = try f.store.effectiveRanks(alloc);
    defer eff.deinit(alloc);
    try testing.expectEqual(@as(i32, 2), eff.get(a).rank);
    try testing.expect(eff.get(a).lifted_by == null);
    try testing.expectEqual(@as(i32, 2), eff.get(b).rank);
    try testing.expect(eff.get(b).lifted_by.?.eql(a));
    try testing.expectEqual(@as(i32, 2), eff.get(c).rank);
    try testing.expect(eff.get(c).lifted_by.?.eql(a)); // the ORIGIN, not the direct waiter

    try f.run(&.{ "show", &b.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: unset (ranks 100; effective 2 via ") != null);
    try f.run(&.{ "show", &c.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: 442 (effective 2 via ") != null);
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: 2\n") != null);

    try f.run(&.{ "show", &b.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":null,\"effective_priority\":2,\"lifted_by\":\"") != null);
    try f.run(&.{ "show", &a.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":2,\"effective_priority\":2") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "lifted_by") == null);
}

test "effective priority: rows say `unset`, never a bare 0 or `-`, and a lift shows N^" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = try addPrio(&f, "plain", 0);
    try f.run(&.{ "next", "--json" });
    // Unset is `null` in JSON, NEVER 0 (a consumer reads 0 as the highest
    // priority): a printer that writes the stored 0 reds both lines.
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":null,\"effective_priority\":100") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":0") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "lifted_by") == null);
    try f.run(&.{ "show", &a.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":null,\"effective_priority\":100") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":0") == null);
    try f.run(&.{ "list", "--json", "--fields", "priority,rank" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"priority\":null,\"rank\":\"unset\"") != null);
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: unset (ranks 100)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "priority: 0") == null);
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "[-/unset]  plain") != null);
    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "  [unset]  plain") != null);
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: unset (ranks 100)\n") != null);

    // A stored rank prints as itself; lifted prints N^ in both views.
    const lo = try addPrio(&f, "ranked", 40);
    const hi = try addPrio(&f, "waiter", 7);
    try f.store.append(.{ .dep = .{ .from = hi, .to = lo } });
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "[-/7^]  ranked") != null);
    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "  [7^]  ranked") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "  [7]  waiter") != null);
}

test "effective priority: a completed task reports its own rank and is never lifted" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const pre = try addPrio(&f, "finished-prereq", 442);
    const w = try addPrio(&f, "waiter", 3);
    try f.store.append(.{ .dep = .{ .from = w, .to = pre } });
    try f.store.append(.{ .setState = .{ .id = pre, .state = .done } });
    try f.run(&.{ "show", &pre.text });
    try testing.expect(std.mem.find(u8, f.out.items, "priority: 442\n") != null);
    try f.run(&.{ "show", &pre.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"effective_priority\":442") != null);
    try f.run(&.{ "list", "--all" });
    try testing.expect(std.mem.find(u8, f.out.items, "  [442]  finished-prereq") != null);
}

test "effective priority: next ordering flips because of a lift, and list follows it" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    // `prereq` is unset (100) and would sort BEHIND `other` (50). `urgent` (10)
    // waits on it, so it is ordered at 10 and comes first.
    const prereq = try addPrio(&f, "prereq-t", 0);
    _ = try addPrio(&f, "other-t", 50);
    const urgent = try addPrio(&f, "urgent-t", 10);
    try f.store.append(.{ .dep = .{ .from = urgent, .to = prereq } });

    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "prereq-t").? < std.mem.find(u8, f.out.items, "other-t").?);
    try testing.expect(std.mem.find(u8, f.out.items, "[-/10^]  prereq-t") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "urgent-t") == null); // not ready

    try f.run(&.{ "list", "--no-body" });
    try testing.expect(std.mem.find(u8, f.out.items, "prereq-t").? < std.mem.find(u8, f.out.items, "other-t").?);

    // Remove the edge: the lift is gone and both orders flip back.
    try f.store.append(.{ .undep = .{ .from = urgent, .to = prereq } });
    try f.run(&.{"next"});
    try testing.expect(std.mem.find(u8, f.out.items, "other-t").? < std.mem.find(u8, f.out.items, "prereq-t").?);
    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "urgent-t").? < std.mem.find(u8, f.out.items, "other-t").?);
    try testing.expect(std.mem.find(u8, f.out.items, "other-t").? < std.mem.find(u8, f.out.items, "prereq-t").?);
}

test "lint: red on a seeded inversion naming prereq and waiter ranks, grouped per prereq, green once re-ranked" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    try testing.expectEqual(cli.CliError.UnknownFlag, f.runExpectErr(&.{ "lint", "--bogus" }));
    try testing.expectEqual(cli.CliError.UsageError, f.runExpectErr(&.{ "lint", "stray" }));
    try f.run(&.{"lint"}); // empty store: clean
    try testing.expect(std.mem.find(u8, f.out.items, "clean") != null);

    const w1 = try addPrio(&f, "waiter-one", 2);
    const w2 = try addPrio(&f, "waiter-two", 9);
    const prereq = try addPrio(&f, "prereq-t", 442);
    try f.store.append(.{ .dep = .{ .from = w1, .to = prereq } });
    try f.store.append(.{ .dep = .{ .from = w2, .to = prereq } });

    const e = f.runExpectErr(&.{"lint"});
    try testing.expectEqual(@as(anyerror, error.PriorityInversions), e);
    // One line for the prereq, strongest waiter first, the other counted.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "prereq "));
    try testing.expect(std.mem.find(u8, f.out.items, "(rank 442)  <- waited on by") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "(rank 2) and 1 more") != null);

    const ej = f.runExpectErr(&.{ "lint", "--json" });
    try testing.expectEqual(@as(anyerror, error.PriorityInversions), ej);
    try testing.expect(std.mem.find(u8, f.out.items, "\"prereq_rank\":442") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "\"waiter_rank\":2,\"other_waiters\":1") != null);
    try testing.expect(std.mem.find(u8, f.out.items, &prereq.text) != null);

    // Equal rank is not an inversion; neither is a prereq stronger than its waiters.
    try f.store.append(.{ .setPriority = .{ .id = prereq, .priority = 2 } });
    try f.run(&.{"lint"});
    try f.store.append(.{ .setPriority = .{ .id = prereq, .priority = 1 } });
    try f.run(&.{"lint"});
}

test "lint: an arc root as a waiter is only a pass-through; a done waiter is clean" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const root = try addPrio(&f, "root", 2);
    try f.store.append(.{ .arcDeclare = .{ .id = root, .declared = true } });
    const x = try addPrio(&f, "x", 442);
    try f.store.append(.{ .dep = .{ .from = root, .to = x } });
    try f.run(&.{"lint"}); // the root's own rank 2 lifts nothing

    const w = try addPrio(&f, "w", 5);
    try f.store.append(.{ .dep = .{ .from = w, .to = x } });
    try testing.expectEqual(@as(anyerror, error.PriorityInversions), f.runExpectErr(&.{"lint"}));
    try f.store.append(.{ .setState = .{ .id = w, .state = .done } });
    try f.run(&.{"lint"});
}

test "write session: a mutating verb on a stale store is refused BEFORE it writes anything (01M8NWABF)" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try f.run(&.{ "add", "first", "--arc" });
    {
        // Another process compacts: renames the snapshot and the log under us.
        var o = Store.open(testing.allocator, io, f.tmp.dir);
        defer o.deinit();
        try o.load();
        _ = try o.compact();
    }
    var sub = try f.tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    const before = try sub.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(before);

    // A write verb with several fields (an add with a tag and a priority).
    const e = f.runExpectErr(&.{ "add", "second", "--tag", "x", "--priority", "3" });
    try testing.expectEqual(@as(anyerror, error.LogChanged), e);
    try testing.expect(std.mem.find(u8, f.out.items, "nothing was written") != null);
    const after = try sub.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(@as(usize, 1), f.store.count());
    // A read-only verb is unaffected, and the lock is not left held.
    try f.run(&.{"list"});
    try f.reopen();
    try f.run(&.{ "add", "third" });
}

test "multi-id state: a refusal under the lock names each id and says nothing was written" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try f.run(&.{ "add", "one", "--arc" });
    try f.run(&.{ "add", "two", "--arc" });
    const a = try f.store.allIds(testing.allocator);
    defer testing.allocator.free(a);
    f.c.no_session = true;
    // Lease `one` from another Store after this one loaded. `no_session` is
    // set, so nothing catches this Store's memory up before the verb runs: its
    // pre-check sees stale state and the refusal comes from the write's own
    // check under the lock.
    var o = Store.open(testing.allocator, io, f.tmp.dir);
    defer o.deinit();
    try o.load();
    try o.append(.{ .setState = .{ .id = a[0], .state = .claimed, .holder = "z" } });
    const e = f.runExpectErr(&.{ "state", &a[0].text, &a[1].text, "claimed", "--holder", "me" });
    try testing.expectEqual(@as(anyerror, error.ClaimRequiresOpen), e);
    try testing.expect(std.mem.find(u8, f.out.items, "already claimed by z") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "1 of 2 refused; nothing written") != null);
    try testing.expectEqual(tracker.State.open, f.store.get(a[1]).?.state);
}

test "write session: the verb's own checks see what other writers appended since load" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try f.run(&.{ "add", "base", "--arc" });
    const ids0 = try f.store.allIds(testing.allocator);
    defer testing.allocator.free(ids0);
    const base = ids0[0];

    // Another process files a task after this one loaded.
    const late = mintId();
    {
        var o = Store.open(testing.allocator, io, f.tmp.dir);
        defer o.deinit();
        try o.load();
        try o.append(.{ .add = .{ .id = late, .title = "late" } });
    }
    // Without a session the verb would fail NoSuchId against stale memory
    // before writing anything; the session catches up first.
    try f.run(&.{ "dep", &late.text, "--needs", &base.text });
    try testing.expect(f.store.get(late) != null);
}

// ------------------------------------------- --fields compact rows (01M5JAXKQ)

fn expectKeys(obj: std.json.ObjectMap, want: []const []const u8) !void {
    try testing.expectEqual(want.len, obj.count());
    for (want, 0..) |k, i| try testing.expectEqualStrings(k, obj.keys()[i]);
}

test "list/next --fields: only the named keys, in the row's own order; default rows unchanged; compacted rows keep `compacted`" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    _ = try compactedRuledDecision(&f);
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "alpha work", .body = "line" } });

    // Argument order is NOT output order: the row's own order wins.
    try f.run(&.{ "next", "--json", "--fields", "title,id,effective_priority" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expect(p.value.array.items.len >= 1);
    for (p.value.array.items) |row| try expectKeys(row.object, &.{ "id", "title", "effective_priority" });

    // Repeatable flag, same result as the comma form; byte-identical output.
    const comma = try alloc.dupe(u8, f.out.items);
    defer alloc.free(comma);
    try f.run(&.{ "next", "--json", "--fields", "effective_priority", "--fields", "id,title" });
    try testing.expectEqualStrings(comma, f.out.items);

    // Without --fields the full row is untouched (every key still there).
    try f.run(&.{ "next", "--json" });
    var full = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer full.deinit();
    try testing.expect(full.value.array.items[0].object.count() > 10);
    try testing.expect(full.value.array.items[0].object.get("body") != null);

    // Compacted rows honour --fields and always keep `compacted`.
    try f.run(&.{ "list", "--json", "--decision", "--all", "--fields", "title" });
    var l = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.value.array.items.len);
    try expectKeys(l.value.array.items[0].object, &.{ "compacted", "title" });
    try testing.expect(l.value.array.items[0].object.get("compacted").?.bool);

    // A live row has no `compacted` key.
    try f.run(&.{ "list", "--json", "--fields", "short,tags,arcs" });
    var lv = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer lv.deinit();
    for (lv.value.array.items) |row| try expectKeys(row.object, &.{ "short", "tags", "arcs" });
}

test "--fields refusals: unknown name lists the valid ones, needs --json, refuses --count" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "t" } });

    for ([_][]const u8{ "next", "list" }) |verb| {
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--json", "--fields", "id,bogus" }));
        try testing.expect(std.mem.find(u8, f.out.items, "'bogus'") != null);
        for (cli.Cli.row_keys) |k| try testing.expect(std.mem.find(u8, f.out.items, k) != null);
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--fields", "id" }));
        try testing.expect(std.mem.find(u8, f.out.items, "--json") != null);
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--json", "--count", "--fields", "id" }));
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--json", "--fields", "" }));
    }
    // The valid spelling still works (the refusals above are not a blanket no).
    try f.run(&.{ "list", "--json", "--fields", "id" });
}

test "row_keys is pinned to what the row emitters actually write, both ways" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const gone = try compactedRuledDecision(&f);

    const arc = mintId();
    const pre = mintId();
    const waiter = mintId();
    const held = mintId();
    const d = try mkDecision(&f, "live fork");
    try f.store.append(.{ .add = .{ .id = arc, .title = "arc root" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = pre, .title = "alpha prereq", .body = "alpha one\n\nbeta two" } });
    try f.store.append(.{ .setPriority = .{ .id = pre, .priority = 500 } });
    try f.store.append(.{ .add = .{ .id = waiter, .title = "waiter" } });
    try f.store.append(.{ .setPriority = .{ .id = waiter, .priority = 10 } });
    try f.store.append(.{ .add = .{ .id = held, .title = "held" } });
    try f.store.append(.{ .dep = .{ .from = waiter, .to = pre } });
    try f.store.append(.{ .in = .{ .task = pre, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .setState = .{ .id = held, .state = .claimed, .holder = "lane" } });
    try f.store.append(.{ .setRuling = .{ .id = d, .by = "bot", .cites = &.{} } });
    try f.store.append(.{ .setState = .{ .id = d, .state = .done } });

    // Two vocabularies: list/next rows against `row_keys`, show rows against
    // `show_keys` (= row_keys + the show-only extras). A key list/next emit
    // that is show-only, or one show emits outside both, fails.
    var seen_list: std.ArrayList([]const u8) = .empty;
    var seen_show: std.ArrayList([]const u8) = .empty;
    defer {
        for (seen_list.items) |k| alloc.free(k);
        seen_list.deinit(alloc);
        for (seen_show.items) |k| alloc.free(k);
        seen_show.deinit(alloc);
    }
    const calls = [_][]const []const u8{
        &.{ "list", "--json", "--all", "--arc", &arc.text, "--snippet", "5", "alpha" },
        &.{ "list", "--json", "--all", "--no-body" },
        &.{ "list", "--json", "--all", "--decision" },
        &.{ "next", "--json" },
        &.{ "list", "--json", "--fields", "rank" },
        // show: live + compacted rows (resolution), a body slice, a match, an
        // absent row and an ambiguous one (candidates).
        &.{ "show", "--json", &pre.text, &gone.text, "--tail", "1" },
        &.{ "show", "--json", &pre.text, "--match", "beta" },
        &.{ "show", "--json", &pre.text, never_id, pre.text[0..6] },
        &.{ "show", "--json", &pre.text, "--fields", "rank,title" },
    };
    for (calls) |args| {
        f.run(args) catch {};
        const is_show = std.mem.eql(u8, args[0], "show");
        const vocab: []const []const u8 = if (is_show) &cli.Cli.show_keys else &cli.Cli.row_keys;
        const seen = if (is_show) &seen_show else &seen_list;
        var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer p.deinit();
        const rows: []const std.json.Value = if (p.value == .array) p.value.array.items else (&[_]std.json.Value{p.value})[0..];
        for (rows) |row| {
            for (row.object.keys()) |k| {
                // Emitted => declared (no key outside the verb's vocabulary).
                const known = for (vocab) |rk| {
                    if (std.mem.eql(u8, rk, k)) break true;
                } else false;
                if (!known) std.debug.print("{s} row key '{s}' missing from its vocabulary\n", .{ args[0], k });
                try testing.expect(known);
                try seen.append(alloc, try alloc.dupe(u8, k));
            }
        }
    }
    // Declared => emitted somewhere (no dead name in either vocabulary).
    for ([2][]const []const u8{ &cli.Cli.row_keys, &cli.Cli.show_only_keys }, [2]*std.ArrayList([]const u8){ &seen_list, &seen_show }) |names, seen| {
        for (names) |rk| {
            const hit = for (seen.items) |k| {
                if (std.mem.eql(u8, rk, k)) break true;
            } else false;
            if (!hit) std.debug.print("vocabulary entry '{s}' was never emitted\n", .{rk});
            try testing.expect(hit);
        }
    }
}

test "--fields validates against the verb's own vocabulary: show-only keys are refused on list/next, accepted on show" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "t" } });
    for (cli.Cli.show_only_keys) |k| {
        for ([_][]const u8{ "list", "next" }) |verb| {
            try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--json", "--fields", k }));
            const at = std.mem.find(u8, f.out.items, "valid: ").? + 7;
            try testing.expect(std.mem.find(u8, f.out.items[at..], "resolution") == null);
            try testing.expect(std.mem.find(u8, f.out.items[at..], "query") == null);
        }
        try f.run(&.{ "show", "--json", &a.text, &a.text, "--fields", k });
    }
}

// ------------------------------------------------ show over several ids

test "show <id> <id>: text dividers, one JSON array, single id stays a bare object" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task", .body = "a1\na2\na3\na4\na5" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "second task", .body = "b1\nb2" } });

    try f.run(&.{ "show", &a.text, &b.text });
    const pos1 = std.mem.find(u8, f.out.items, "first task").?;
    const div = std.mem.find(u8, f.out.items, "==> ").?;
    const pos2 = std.mem.find(u8, f.out.items, "second task").?;
    try testing.expect(div < pos1);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, "==> "));
    try testing.expect(pos1 < pos2);

    try f.run(&.{ "show", &a.text, &b.text, "--json" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.value.array.items.len);
    try testing.expectEqualStrings("first task", p.value.array.items[0].object.get("title").?.string);
    try testing.expectEqualStrings("second task", p.value.array.items[1].object.get("title").?.string);

    // NEGATIVE: one id is still one object, with no divider.
    try f.run(&.{ "show", &a.text, "--json" });
    var one = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer one.deinit();
    try testing.expect(one.value == .object);
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "==> ") == null);
}

test "show several ids: each id is a row with its resolution; a miss does not hide the rest; exit 1" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task" } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "twin one" } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "twin two" } });

    // Text: the live block is shown, the miss is a one-line status.
    const e = f.runExpectErr(&.{ "show", &a.text, never_id, a.text[0..6] });
    try testing.expectEqual(@as(anyerror, error.NoSuchId), e);
    try testing.expect(std.mem.find(u8, f.out.items, "first task") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "absent: no task matches '01ZZZZ") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "ambiguous: '") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "twin one") != null);
    try testing.expect(std.mem.find(u8, f.warn.items, "2 of 3 ids did not resolve") != null);
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(e));

    // JSON: one array, every row has `query` + `resolution`.
    try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", "--json", &a.text, never_id, a.text[0..6] }));
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    const rows = p.value.array.items;
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("live", rows[0].object.get("resolution").?.string);
    try testing.expectEqualStrings(&a.text, rows[0].object.get("query").?.string);
    try testing.expectEqualStrings("first task", rows[0].object.get("title").?.string);
    try testing.expectEqualStrings("absent", rows[1].object.get("resolution").?.string);
    try testing.expectEqualStrings(never_id, rows[1].object.get("query").?.string);
    try testing.expectEqualStrings("ambiguous", rows[2].object.get("resolution").?.string);
    try testing.expect(rows[2].object.get("candidates").?.array.items.len >= 3);
    try testing.expect(rows[2].object.get("candidates").?.array.items[0].object.get("title") != null);

    // NEGATIVE: all ids live => exit 0 (no error), every row live.
    try f.run(&.{ "show", "--json", &a.text, &a.text });
    var ok = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer ok.deinit();
    for (ok.value.array.items) |r| try testing.expectEqualStrings("live", r.object.get("resolution").?.string);
}

test "show several ids: a COMPACTED id resolves compacted (exit 0), never absent; a single compacted id still exits 2" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const gone = ulid.mintAt(io, 5_000_001);
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated work", .short = gone.text[0..9] } });
    try f.store.append(.{ .add = .{ .id = live, .title = "still open" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();

    // Multi: all resolve (one compacted) => success, not exit 2.
    try f.run(&.{ "show", &live.text, gone.text[0..9] });
    try testing.expect(std.mem.find(u8, f.out.items, "still open") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "COMPACTED") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "graduated work") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "absent") == null);

    try f.run(&.{ "show", "--json", gone.text[0..9], &live.text });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqualStrings("compacted", p.value.array.items[0].object.get("resolution").?.string);
    try testing.expect(p.value.array.items[0].object.get("compacted").?.bool);
    try testing.expectEqualStrings("live", p.value.array.items[1].object.get("resolution").?.string);
    try testing.expect(p.value.array.items[1].object.get("compacted") == null);

    // A compacted + an absent id: the compacted one is still compacted, and the
    // exit is the absent one's (1), not 2.
    const e = f.runExpectErr(&.{ "show", "--json", gone.text[0..9], never_id });
    try testing.expectEqual(@as(anyerror, error.NoSuchId), e);
    var q = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer q.deinit();
    try testing.expectEqualStrings("compacted", q.value.array.items[0].object.get("resolution").?.string);
    try testing.expectEqualStrings("absent", q.value.array.items[1].object.get("resolution").?.string);

    // Single id: unchanged exit 2.
    try testing.expectEqual(@as(anyerror, error.CompactedId), f.runExpectErr(&.{ "show", gone.text[0..9] }));
    try testing.expectEqual(cli.ExitCode.compacted, cli.exitCodeFor(error.CompactedId));
}

test "show --ids -: ids from stdin, one per line, blank lines ignored; no stdin wired is a usage error" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "second task" } });

    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", "--ids", "-" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", "--ids", "x" }));

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "{s}\n\n  {s}\r\n", .{ &a.text, &b.text });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "ids.txt", .data = buf.items });
    const file = try f.tmp.dir.openFile(io, "ids.txt", .{});
    defer file.close(io);
    f.c.stdin = file;
    defer f.c.stdin = null;
    try f.run(&.{ "show", "--ids", "-", "--json", "--fields", "title" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.value.array.items.len);
    try testing.expectEqualStrings("second task", p.value.array.items[1].object.get("title").?.string);
    // --fields keeps `query`/`resolution` and drops everything else.
    try expectKeys(p.value.array.items[0].object, &.{ "query", "resolution", "title" });
}

test "a store that will not load is exit 3 (unavailable), never a per-id verdict; request-shaped misses are exit 1" {
    // main.zig maps a failed `Store.load` to ExitCode.unavailable before any verb
    // runs, multi-id `show` included. Prove a corrupt store really fails to load
    // with an error that maps to 3, while the per-id verdicts (absent, ambiguous)
    // map to 1 — the only errors `classify` turns into rows.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = "not json at all\n" });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    const e = if (s.load()) |_| return error.TestExpectedLoadFailure else |err| err;
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(e));
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(error.NoSuchId));
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(error.AmbiguousId));
}

test "show --head/--tail slice each body by lines with an elision marker; refusals" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "long", .body = "a1\na2\na3\na4\na5" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "short", .body = "b1\nb2" } });

    try f.run(&.{ "show", &a.text, &b.text, "--head", "2" });
    try testing.expect(std.mem.find(u8, f.out.items, "  a2\n  [... 3 more line(s) elided]\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "a3") == null);
    // The short body fits: whole, no marker for it.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "elided"));
    try testing.expect(std.mem.find(u8, f.out.items, "  b2\n") != null);

    try f.run(&.{ "show", &a.text, "--tail", "2" });
    try testing.expect(std.mem.find(u8, f.out.items, "  [... 3 earlier line(s) elided]\n  a4\n  a5\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "a3") == null);

    try f.run(&.{ "show", &a.text, "--tail", "2", "--json" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqualStrings("a4\na5", p.value.object.get("body").?.string);
    try testing.expectEqual(@as(i64, 3), p.value.object.get("body_elided").?.integer);
    // A body that fits carries no body_elided.
    try f.run(&.{ "show", &b.text, "--tail", "9", "--json" });
    var q = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer q.deinit();
    try testing.expect(q.value.object.get("body_elided") == null);

    // Refusals.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--head", "1", "--tail", "1" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--head", "0" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--body", "--tail", "1" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, &b.text, "--body" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{"show"}));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--head", "1", "--match", "a1" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--context", "1" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--body", "--match", "a1" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--body", "--json", "--fields", "id" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--fields", "id" }));
    // Raw --body of one id is still the verbatim bytes.
    try f.run(&.{ "show", &a.text, "--body" });
    try testing.expectEqualStrings("a1\na2\na3\na4\na5\n", f.out.items);
}

test "show --match: matching paragraphs with line numbers, --context widens, merged runs; no match; compacted bodies too" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "t", .body = "intro\nmore intro\n\nHELD: wait for scott\nsecond held line\n\nunrelated\n\ntail note held again" } });

    try f.run(&.{ "show", &a.text, "--match", "held" });
    try testing.expect(std.mem.find(u8, f.out.items, "  4: HELD: wait for scott\n  5: second held line\n  --\n  9: tail note held again\n") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "intro") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "unrelated") == null);

    // --context 2 widens each run by two lines either side; the two runs then
    // overlap and merge into one (no `--` separator).
    try f.run(&.{ "show", &a.text, "--match", "held", "--context", "2" });
    try testing.expect(std.mem.find(u8, f.out.items, "  --\n") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "  7: unrelated\n") != null);

    try f.run(&.{ "show", &a.text, "--match", "nothing-like-this" });
    try testing.expect(std.mem.find(u8, f.out.items, "(no paragraph matches 'nothing-like-this')") != null);

    try f.run(&.{ "show", &a.text, "--match", "scott", "--json" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    const m = p.value.object.get("body_match").?.array.items;
    try testing.expectEqual(@as(usize, 1), m.len);
    try testing.expectEqual(@as(i64, 4), m[0].object.get("line").?.integer);
    try testing.expectEqualStrings("HELD: wait for scott\nsecond held line", m[0].object.get("text").?.string);
    try testing.expectEqualStrings("HELD: wait for scott\nsecond held line", p.value.object.get("body").?.string);
}

test "show --fields narrows one object; rank is the list rank text; holder/arc/arcs/prereqs/decision/tags selectable" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "t", .tags = &.{"x"} } });
    try f.store.append(.{ .setState = .{ .id = a, .state = .claimed, .holder = "lane" } });

    try f.run(&.{ "show", &a.text, "--json", "--fields", "tags,id,rank,holder,decision,arc,arcs,prereqs,state,short" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    // decision/arc are flags emitted only when true, so absent here.
    try expectKeys(p.value.object, &.{ "id", "short", "state", "rank", "holder", "tags", "prereqs", "arcs" });
    try testing.expectEqualStrings("unset", p.value.object.get("rank").?.string);
    try testing.expectEqualStrings("lane", p.value.object.get("holder").?.string);
    // An unknown key is refused with the vocabulary.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &a.text, "--json", "--fields", "nope" }));
    try testing.expect(std.mem.find(u8, f.out.items, "valid: ") != null);
}

// ------------------------------- --holder / --priority / --count-by (01M6RFY2C)

fn tallySum(f: *Fixture, args: []const []const u8) !usize {
    try f.run(args);
    var parsed = try std.json.parseFromSlice(std.json.Value, f.alloc, f.out.items, .{});
    defer parsed.deinit();
    var sum: usize = 0;
    for (parsed.value.array.items) |row| sum += @intCast(row.object.get("n").?.integer);
    return sum;
}

const CountByScene = struct { root: Ulid, a: Ulid, b: Ulid, c: Ulid, d: Ulid };

/// a: rank 5, tags x,y, in arc, leased lane-1.  b: unset, tag x, in arc, leased
/// lane-2.  c: unset, bare, open.  d: rank 200, tag y, open.
fn countByScene(f: *Fixture) !CountByScene {
    const s: CountByScene = .{ .root = mintId(), .a = mintId(), .b = mintId(), .c = mintId(), .d = mintId() };
    try f.store.append(.{ .add = .{ .id = s.root, .title = "the arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = s.root, .declared = true } });
    try f.store.append(.{ .add = .{ .id = s.a, .title = "alpha", .tags = &.{ "x", "y" } } });
    try f.store.append(.{ .setPriority = .{ .id = s.a, .priority = 5 } });
    try f.store.append(.{ .in = .{ .task = s.a, .arc = s.root, .seq = 1 } });
    try f.store.append(.{ .add = .{ .id = s.b, .title = "bravo", .tags = &.{"x"} } });
    try f.store.append(.{ .in = .{ .task = s.b, .arc = s.root, .seq = 2 } });
    try f.store.append(.{ .add = .{ .id = s.c, .title = "charlie" } });
    try f.store.append(.{ .add = .{ .id = s.d, .title = "delta", .tags = &.{"y"} } });
    try f.store.append(.{ .setPriority = .{ .id = s.d, .priority = 200 } });
    try f.run(&.{ "state", &s.a.text, "claimed", "--holder", "lane-1" });
    try f.run(&.{ "state", &s.b.text, "claimed", "--holder", "lane-2" });
    return s;
}

test "list --holder: exact match includes the holder's rows and excludes the rest" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const s = try countByScene(&f);
    try f.run(&.{ "list", "--holder", "lane-1" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "bravo") == null);
    try testing.expect(std.mem.find(u8, f.out.items, "charlie") == null);
    // Exact, not a prefix or substring; and an unleased task never matches.
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--holder", "lane", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--holder", "LANE-1", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--holder", "lane-2", "--count" }));
    // Composes with the other filters.
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--holder", "lane-1", "--tag", "x", "--arc", &s.root.text, "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--holder", "lane-1", "--tag", "nope", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--holder", "lane-1", "--state", "open", "--count" }));
    // A released lease no longer matches.
    try f.run(&.{ "release", "--holder", "lane-1" });
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--holder", "lane-1", "--count" }));
    // `next` never holds leased work, so --holder there is an error pointing at list.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--holder", "lane-2" }));
    try testing.expect(std.mem.find(u8, f.out.items, "trk list --holder") != null);
    try testing.expectEqual(@as(anyerror, error.MissingArgument), f.runExpectErr(&.{ "list", "--holder" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--holder", "" }));
}

test "list --priority: unset/set test the stored rank, a range the effective rank; ends inclusive and optional" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try countByScene(&f);
    try f.run(&.{ "list", "--kind", "task", "--priority", "unset" });
    try testing.expect(std.mem.find(u8, f.out.items, "bravo") != null and std.mem.find(u8, f.out.items, "charlie") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "alpha") == null and std.mem.find(u8, f.out.items, "delta") == null);
    try f.run(&.{ "list", "--kind", "task", "--priority", "set" });
    try testing.expect(std.mem.find(u8, f.out.items, "alpha") != null and std.mem.find(u8, f.out.items, "delta") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "bravo") == null and std.mem.find(u8, f.out.items, "charlie") == null);
    // Ranges: inclusive on both ends, open ends, unset sits at 100.
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--priority", "5..5", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--priority", "..10", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--priority", "6..99", "--count" }));
    try testing.expectEqual(@as(usize, 3), try countOf(&f, &.{ "list", "--kind", "task", "--priority", "100..", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--kind", "task", "--priority", "101..", "--count" }));
    try testing.expectEqual(@as(usize, 3), try countOf(&f, &.{ "list", "--kind", "task", "--priority", "..100", "--count" }));
    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "list", "--kind", "task", "--priority", "unset", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--priority", "unset", "--holder", "lane-2", "--count" }));
    // Validation.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--priority", "10..5" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--priority", ".." }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--priority", "7" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--priority", "bogus" }));
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "list", "--priority", "a..3" }));
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "list", "--priority", "3..b" }));
}

test "next --priority ranges follow the effective (lifted) rank; unset follows the stored one" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const waiter = try addPrio(&f, "waiter", 5);
    const pre = try addPrio(&f, "prereq", 0);
    _ = try addPrio(&f, "bystander", 0);
    try f.store.append(.{ .dep = .{ .from = waiter, .to = pre } });
    // ready = prereq (lifted to 5) and bystander (unset).
    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "next", "--count" }));
    try f.run(&.{ "next", "--priority", "..10" });
    try testing.expect(std.mem.find(u8, f.out.items, "prereq") != null and std.mem.find(u8, f.out.items, "bystander") == null);
    try f.run(&.{ "next", "--priority", "100.." });
    try testing.expect(std.mem.find(u8, f.out.items, "bystander") != null and std.mem.find(u8, f.out.items, "prereq") == null);
    // Stored: the lifted prereq is still unset, and `set` finds nothing ready.
    try testing.expectEqual(@as(usize, 2), try countOf(&f, &.{ "next", "--priority", "unset", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "next", "--priority", "set", "--count" }));
    // A lifted rank groups with its numeric value; unset only when nothing lifts.
    try f.run(&.{ "next", "--count-by", "rank" });
    try testing.expectEqualStrings("5\t1\nunset\t1\n", f.out.items);
    try f.run(&.{ "list", "--count-by", "rank", "--json" });
    try testing.expectEqualStrings("[{\"key\":\"5\",\"n\":2},{\"key\":\"unset\",\"n\":1}]\n", f.out.items);
}

fn withExtra(a: *std.ArrayList([]const u8), extra: []const []const u8) ![]const []const u8 {
    try a.appendSlice(testing.allocator, extra);
    return a.items;
}

test "list --count-by: groups, ordering and JSON; single-valued sums equal --count" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const s = try countByScene(&f);
    try f.run(&.{ "list", "--kind", "task", "--count-by", "state" });
    try testing.expectEqualStrings("claimed\t2\nopen\t2\n", f.out.items);
    try f.run(&.{ "list", "--kind", "task", "--count-by", "state", "--json" });
    try testing.expectEqualStrings("[{\"key\":\"claimed\",\"n\":2},{\"key\":\"open\",\"n\":2}]\n", f.out.items);
    try f.run(&.{ "list", "--kind", "task", "--count-by", "holder" });
    try testing.expectEqualStrings("\t2\nlane-1\t1\nlane-2\t1\n", f.out.items);
    try f.run(&.{ "list", "--kind", "task", "--count-by", "rank" });
    try testing.expectEqualStrings("5\t1\n200\t1\nunset\t2\n", f.out.items);
    // Multi-valued: a task counts toward each tag.
    try f.run(&.{ "list", "--kind", "task", "--count-by", "tag" });
    try testing.expectEqualStrings("\t1\nx\t2\ny\t2\n", f.out.items);
    try f.run(&.{ "list", "--kind", "task", "--count-by", "arc" });
    try testing.expect(std.mem.startsWith(u8, f.out.items, "\t2\n"));
    const rest = f.out.items["\t2\n".len..];
    const tab = std.mem.findScalar(u8, rest, '\t').?;
    try testing.expect(std.mem.startsWith(u8, &s.root.text, rest[0..tab]));
    try testing.expectEqualStrings("\t2\n", rest[tab..]);
    // Ignores --limit/--offset; honours other filters; empty match is empty.
    try f.run(&.{ "list", "--kind", "task", "--count-by", "state", "--limit", "1", "--offset", "1" });
    try testing.expectEqualStrings("claimed\t2\nopen\t2\n", f.out.items);
    try f.run(&.{ "list", "--kind", "task", "--tag", "x", "--count-by", "state" });
    try testing.expectEqualStrings("claimed\t2\n", f.out.items);
    try f.run(&.{ "list", "--tag", "nonesuch", "--count-by", "state" });
    try testing.expectEqualStrings("", f.out.items);
    try f.run(&.{ "list", "--tag", "nonesuch", "--count-by", "state", "--json" });
    try testing.expectEqualStrings("[]\n", f.out.items);
    // The groups of a single-valued key sum to --count, under assorted filters.
    const filters = [_][]const []const u8{
        &.{},
        &.{ "--kind", "task" },
        &.{ "--arc", &s.root.text },
        &.{ "--priority", "..100" },
        &.{ "--priority", "set", "--state", "claimed" },
        &.{ "--no-arc", "--all" },
        &.{ "--holder", "lane-1" },
    };
    for (filters) |flt| {
        for ([_][]const u8{ "state", "holder", "rank" }) |key| {
            var a: std.ArrayList([]const u8) = .empty;
            defer a.deinit(testing.allocator);
            try a.append(testing.allocator, "list");
            try a.appendSlice(testing.allocator, flt);
            const n = try countOf(&f, try withExtra(&a, &.{"--count"}));
            _ = a.pop();
            const sum = try tallySum(&f, try withExtra(&a, &.{ "--count-by", key, "--json" }));
            try testing.expectEqual(n, sum);
        }
    }
    // Multi-valued sums may exceed --count.
    try testing.expect(try tallySum(&f, &.{ "list", "--kind", "task", "--count-by", "tag", "--json" }) > try countOf(&f, &.{ "list", "--kind", "task", "--count" }));
    // Same for next.
    for ([_][]const u8{ "state", "holder", "rank" }) |key| {
        try testing.expectEqual(try countOf(&f, &.{ "next", "--count" }), try tallySum(&f, &.{ "next", "--count-by", key, "--json" }));
    }
}

test "--count-by: bad key, --count together, and misspelled flags are usage errors" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try countByScene(&f);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--count-by", "bogus" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "next", "--count-by", "owner" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "list", "--count", "--count-by", "state" }));
    try testing.expectEqual(@as(anyerror, error.MissingArgument), f.runExpectErr(&.{ "list", "--count-by" }));
    try testing.expectEqual(@as(anyerror, error.UnknownFlag), f.runExpectErr(&.{ "list", "--count-bye", "state" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--count-by") != null);
    try testing.expectEqual(@as(anyerror, error.UnknownFlag), f.runExpectErr(&.{ "list", "--holdr", "x" }));
    try testing.expect(std.mem.find(u8, f.out.items, "--holder") != null);
}

test "--count-by on compacted rows: state = end state, arc from the tombstone, the rest the empty key" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try compactedRuledDecision(&f);
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--decision", "--all", "--count" }));
    try f.run(&.{ "list", "--decision", "--all", "--count-by", "state" });
    try testing.expectEqualStrings("archived\t1\n", f.out.items);
    for ([_][]const u8{ "arc", "holder", "rank", "tag" }) |key| {
        try f.run(&.{ "list", "--decision", "--all", "--count-by", key });
        try testing.expectEqualStrings("\t1\n", f.out.items);
    }
    // A tombstone has no lease and no rank, so those filters exclude it.
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--decision", "--all", "--holder", "x", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--decision", "--all", "--priority", "unset", "--count" }));
    try testing.expectEqual(@as(usize, 0), try countOf(&f, &.{ "list", "--decision", "--all", "--priority", "..200", "--count" }));
}

test "--count-by arc: a compacted member counts toward its tombstone arc" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const root = mintId();
    const m = mintId();
    try f.store.append(.{ .add = .{ .id = root, .title = "arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = root, .declared = true } });
    try f.store.append(.{ .add = .{ .id = m, .title = "graduated member" } });
    try f.store.append(.{ .in = .{ .task = m, .arc = root, .seq = 1 } });
    try f.store.append(.{ .setState = .{ .id = m, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--arc", &root.text, "--all", "graduated", "--count" }));
    try f.run(&.{ "list", "--arc", &root.text, "--all", "graduated", "--count-by", "arc" });
    const tab = std.mem.findScalar(u8, f.out.items, '\t').?;
    try testing.expect(std.mem.startsWith(u8, &root.text, f.out.items[0..tab]));
    try testing.expectEqualStrings("\t1\n", f.out.items[tab..]);
    try f.run(&.{ "list", "--arc", &root.text, "--all", "graduated", "--count-by", "state" });
    try testing.expectEqualStrings("archived\t1\n", f.out.items);
}

fn sumsEqualCount(f: *Fixture, flt: []const []const u8) !void {
    for ([_][]const u8{ "state", "holder", "rank" }) |key| {
        var a: std.ArrayList([]const u8) = .empty;
        defer a.deinit(testing.allocator);
        try a.append(testing.allocator, "list");
        try a.appendSlice(testing.allocator, flt);
        const n = try countOf(f, try withExtra(&a, &.{"--count"}));
        _ = a.pop();
        const sum = try tallySum(f, try withExtra(&a, &.{ "--count-by", key, "--json" }));
        try testing.expectEqual(n, sum);
    }
}

test "--count-by sums equal --count over compacted rows: --decision, --all <term>, mixed" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try compactedRuledDecision(&f);
    const filters = [_][]const []const u8{
        &.{ "--decision", "--all" },
        &.{ "--all", "graduated" },
        &.{ "--all", "i" },
        &.{ "--all", "i", "--kind", "task" },
        &.{ "--state", "archived", "wire" },
    };
    for (filters) |flt| {
        try sumsEqualCount(&f, flt);
        const cargs = try listCountArgs(flt);
        defer testing.allocator.free(cargs);
        try testing.expect(try countOf(&f, cargs) > 0);
    }
    // `list --all <term>` without --arc: the compacted match groups by its end state.
    try f.run(&.{ "list", "--all", "graduated", "--count-by", "state" });
    try testing.expectEqualStrings("archived\t1\n", f.out.items);
    // Mixed live and compacted under one term.
    try f.run(&.{ "list", "--all", "i", "--count-by", "state" });
    try testing.expectEqualStrings("archived\t2\nopen\t1\n", f.out.items);
}

fn listCountArgs(flt: []const []const u8) ![]const []const u8 {
    const buf = try testing.allocator.alloc([]const u8, flt.len + 2);
    buf[0] = "list";
    @memcpy(buf[1 .. 1 + flt.len], flt);
    buf[buf.len - 1] = "--count";
    return buf;
}

test "--count-by keys: escapes, the empty no-value key and a literal `-` stay distinct" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const odd = mintId();
    const dash = mintId();
    const bare = mintId();
    try f.store.append(.{ .add = .{ .id = odd, .title = "odd tags", .tags = &.{ "a\tb", "c\nd", "e\\f" } } });
    try f.store.append(.{ .add = .{ .id = dash, .title = "dash tag", .tags = &.{"-"} } });
    try f.store.append(.{ .add = .{ .id = bare, .title = "bare" } });
    try f.run(&.{ "list", "--count-by", "tag" });
    // No-value (empty) first, then `-`, then the escaped keys; no raw TAB or
    // newline inside a key.
    try testing.expectEqualStrings("\t1\n-\t1\na\\tb\t1\nc\\nd\t1\ne\\\\f\t1\n", f.out.items);
    try f.run(&.{ "list", "--count-by", "tag", "--json" });
    try testing.expectEqualStrings("[{\"key\":null,\"n\":1},{\"key\":\"-\",\"n\":1},{\"key\":\"a\\tb\",\"n\":1},{\"key\":\"c\\nd\",\"n\":1},{\"key\":\"e\\\\f\",\"n\":1}]\n", f.out.items);
    // A holder literally named `-` is its own group, apart from "no holder".
    try f.run(&.{ "state", &dash.text, "claimed", "--holder", "-" });
    try f.run(&.{ "list", "--count-by", "holder" });
    try testing.expectEqualStrings("\t2\n-\t1\n", f.out.items);
    try f.run(&.{ "list", "--count-by", "holder", "--json" });
    try testing.expectEqualStrings("[{\"key\":null,\"n\":2},{\"key\":\"-\",\"n\":1}]\n", f.out.items);
    // Holders are never empty: the write is refused.
    try testing.expectEqual(@as(anyerror, error.HolderRequired), f.runExpectErr(&.{ "state", &bare.text, "claimed", "--holder", "" }));
    try testing.expectEqual(tracker.State.open, f.store.get(bare).?.state);
}

test "--priority bounds: digits only, i32 range, surrounding whitespace trimmed" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try countByScene(&f);
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "list", "--priority", "1_0..20" }));
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "list", "--priority", "+5..20" }));
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "list", "--priority", "-..20" }));
    try testing.expectEqual(@as(anyerror, error.BadNumber), f.runExpectErr(&.{ "list", "--priority", "..99999999999" }));
    try testing.expect(std.mem.find(u8, f.out.items, "out of range") != null);
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--priority", " ..10 ", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--priority", " 5 .. 5 ", "--count" }));
    try testing.expectEqual(@as(usize, 1), try countOf(&f, &.{ "list", "--priority", " unset ", "--holder", "lane-2", "--count" }));
    try testing.expectEqual(@as(usize, 4), try countOf(&f, &.{ "list", "--kind", "task", "--priority", "-5..", "--count" }));
}

test "--count-by rank sorts numbers, then unset, then the no-value key" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    _ = try compactedRuledDecision(&f);
    _ = try addPrio(&f, "p9", 9);
    _ = try addPrio(&f, "p30", 30);
    // Live rows plus a compacted row (no-value key).
    try f.run(&.{ "list", "--all", "--decision", "--count-by", "rank" });
    try testing.expectEqualStrings("\t1\n", f.out.items);
    try f.run(&.{ "list", "--all", "i", "--count-by", "rank", "--json" });
    try testing.expectEqualStrings("[{\"key\":\"unset\",\"n\":1},{\"key\":null,\"n\":2}]\n", f.out.items);
    try f.run(&.{ "list", "--count-by", "rank" });
    try testing.expectEqualStrings("9\t1\n30\t1\nunset\t1\n", f.out.items);
}

test "an empty tag is refused, so the empty --count-by key stays unambiguous" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "add", "x", "--tag", "" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "decision", "x", "--tag", "" }));
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "edit", &(try addPrio(&f, "t", 0)).text, "--add-tag", "" }));
}

test "--count-by tag skips legacy empty tags: they never join the no-value bucket" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "mixed", .tags = &.{ "", "real" } } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "only empty", .tags = &.{""} } });
    try f.store.append(.{ .add = .{ .id = mintId(), .title = "bare" } });
    try f.run(&.{ "list", "--count-by", "tag" });
    try testing.expectEqualStrings("\t2\nreal\t1\n", f.out.items);
}

const StdinRun = struct {
    c: *cli.Cli,
    args: []const []const u8,
    err: ?anyerror = null,

    fn run(self: *StdinRun) void {
        self.c.run(self.args) catch |e| {
            self.err = e;
        };
    }
};

test "a body read from stdin is read BEFORE the write session opens (no lock held while a producer is slow)" {
    if (@import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const task = mintId();
    try f.store.append(.{ .add = .{ .id = task, .title = "t", .body = "old" } });

    var fds: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), std.os.linux.pipe2(&fds, .{ .CLOEXEC = true }));
    const rd: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer _ = std.os.linux.close(fds[0]);
    f.c.stdin = rd;

    // Cleanup that also runs when an assertion below fails: closing the write end
    // lets the blocked reader finish, so the join can never hang a failed test.
    var write_open = true;
    defer if (write_open) {
        _ = std.os.linux.close(fds[1]);
    };

    const Gate = struct {
        entered: std.atomic.Value(bool) = .init(false),
        fn fire(ctx: *anyopaque) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.entered.store(true, .release);
        }
    };
    var gate: Gate = .{};
    f.c.test_before_stdin_read = .{ .ctx = &gate, .run = Gate.fire };

    var run: StdinRun = .{ .c = f.c, .args = &.{ "edit", &task.text, "--append-body", "-" } };
    const th = try std.Thread.spawn(.{}, StdinRun.run, .{&run});
    var joined = false;
    defer if (!joined) {
        if (write_open) {
            _ = std.os.linux.close(fds[1]);
            write_open = false;
        }
        th.join();
    };

    // The verb is about to block reading the empty pipe. If it held the log's
    // exclusive lock here, this write (and every reader) would wait on it forever;
    // with the stdin read ahead of the session it goes straight through. Probe the
    // lock without blocking, so a regression fails instead of hanging.
    var spins: usize = 0;
    while (!gate.entered.load(.acquire)) : (spins += 1) {
        if (spins > 10_000) return error.TestUnexpectedResult; // the verb never reached the read
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .real);
    }
    {
        var sub = try f.tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        const log = try sub.openFile(io, tracker.store.log_name, .{ .mode = .read_write });
        defer log.close(io);
        try testing.expect(try Store.probeLock(io, log, .exclusive)); // not held across the slow read
    }
    {
        var o = try support.loaded(f.tmp.dir);
        defer o.deinit();
        try o.append(.{ .setPriority = .{ .id = task, .priority = 4 } });
    }
    const text = "from the slow producer\n";
    _ = std.os.linux.write(fds[1], text, text.len);
    _ = std.os.linux.close(fds[1]);
    write_open = false;
    th.join();
    joined = true;
    if (run.err) |e| return e;
    try testing.expect(std.mem.find(u8, f.store.get(task).?.body, "from the slow producer") != null);
    try testing.expectEqual(@as(i32, 4), f.store.get(task).?.priority); // the session caught up with it
}

test "dry-run verbs take no write session and pass the read-only gate" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    try f.run(&.{ "add", "t", "--arc" });
    var o = Store.open(testing.allocator, io, f.tmp.dir);
    defer o.deinit();
    try o.load();
    _ = try o.compact(); // the log and snapshot now differ from what `f` loaded
    // A session would refuse (LogChanged); a preview must not.
    try f.run(&.{ "archive", "--dry-run" });
    f.c.read_only = true;
    try f.run(&.{ "archive", "--dry-run" });
}

test "show --ids -: a flag-shaped line is an absent row, not an abort; empty stdin is an empty answer; lowercase ids resolve" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task" } });
    try f.store.append(.{ .add = .{ .id = b, .title = "second task" } });

    var lower: [ulid.len]u8 = undefined;
    _ = std.ascii.lowerString(&lower, &b.text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "{s}\n-x\n{s}\n", .{ &a.text, &lower });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "ids.txt", .data = buf.items });
    {
        const file = try f.tmp.dir.openFile(io, "ids.txt", .{});
        defer file.close(io);
        f.c.stdin = file;
        defer f.c.stdin = null;
        try testing.expectEqual(@as(anyerror, error.NoSuchId), f.runExpectErr(&.{ "show", "--ids", "-", "--json" }));
        var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
        defer p.deinit();
        const rows = p.value.array.items;
        try testing.expectEqual(@as(usize, 3), rows.len);
        try testing.expectEqualStrings("live", rows[0].object.get("resolution").?.string);
        try testing.expectEqualStrings("absent", rows[1].object.get("resolution").?.string);
        try testing.expectEqualStrings("-x", rows[1].object.get("query").?.string);
        try testing.expectEqualStrings("live", rows[2].object.get("resolution").?.string);
        try testing.expectEqualStrings("second task", rows[2].object.get("title").?.string);
    }

    // Empty and blank-only stdin: `[]` / nothing, exit 0.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "blank.txt", .data = "\n  \n\r\n" });
    const file = try f.tmp.dir.openFile(io, "blank.txt", .{});
    defer file.close(io);
    f.c.stdin = file;
    defer f.c.stdin = null;
    try f.run(&.{ "show", "--ids", "-", "--json" });
    try testing.expectEqualStrings("[]\n", f.out.items);
    const file2 = try f.tmp.dir.openFile(io, "blank.txt", .{});
    defer file2.close(io);
    f.c.stdin = file2;
    try f.run(&.{ "show", "--ids", "-" });
    try testing.expectEqualStrings("", f.out.items);
}

test "show multi mode: a non-verdict error (out of memory) propagates as exit 3 and is never turned into an absent row" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task" } });
    // Fail the Nth allocation for every N: each run either succeeds whole or
    // fails with OutOfMemory (exit 3) — never with a verdict (NoSuchId, ...)
    // and never with a half-written success.
    const real = f.c.gpa;
    defer f.c.gpa = real;
    var n: usize = 0;
    var saw_oom = false;
    while (n < 400) : (n += 1) {
        var failing = std.testing.FailingAllocator.init(real, .{ .fail_index = n });
        f.c.gpa = failing.allocator();
        f.out.clearRetainingCapacity();
        f.warn.clearRetainingCapacity();
        f.c.run(&.{ "show", "--json", &a.text, a.text[0..6], never_id }) catch |e| {
            if (e == error.NoSuchId) {
                // The only legitimate failure is the absent never_id, and only
                // once every row was written.
                try testing.expect(std.mem.endsWith(u8, f.out.items, "]\n"));
                continue;
            }
            try testing.expectEqual(@as(anyerror, error.OutOfMemory), e);
            try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(e));
            saw_oom = true;
        };
    }
    try testing.expect(saw_oom);
}

test "show multi mode: exact frozen short wins over longer extending shorts; a compacted short a live short extends stays compacted" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const gone = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const live = try ulid.parse("0123456789BBCDEFGHJKMNPQRS");
    const base = try ulid.parse("0123456789ACCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = gone, .title = "graduated work", .short = "012345678" } });
    try f.store.append(.{ .setState = .{ .id = gone, .state = .archived } });
    try f.run(&.{"compact"});
    try f.reopen();
    try f.store.append(.{ .add = .{ .id = live, .title = "later mint", .short = "0123456789B" } });
    try f.store.append(.{ .add = .{ .id = base, .title = "base task", .short = "0123456789A" } });
    // Exact tier among LIVE ids: "0123456789D" is one task's frozen short AND a
    // prefix of the next task's id, whose own short extends it.
    const exact = try ulid.parse("0123456789DACDEFGHJKMNPQRS");
    const longer = try ulid.parse("0123456789DBCDEFGHJKMNPQRS");
    try f.store.append(.{ .add = .{ .id = exact, .title = "exact owner", .short = "0123456789D" } });
    try f.store.append(.{ .add = .{ .id = longer, .title = "longer short", .short = "0123456789DB" } });

    try f.run(&.{ "show", "--json", "012345678", "0123456789B", "0123456789a" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    const rows = p.value.array.items;
    try testing.expectEqualStrings("compacted", rows[0].object.get("resolution").?.string);
    try testing.expectEqualStrings("graduated work", rows[0].object.get("title").?.string);
    try testing.expectEqualStrings("live", rows[1].object.get("resolution").?.string);
    try testing.expectEqualStrings("later mint", rows[1].object.get("title").?.string);
    // Lowercase prefix resolves like uppercase.
    try testing.expectEqualStrings("base task", rows[2].object.get("title").?.string);
    // NEGATIVE: not silently the live task that extends the compacted short.
    try testing.expect(std.mem.find(u8, f.out.items, "\"later mint\"") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "\"later mint\""));
    // The exact tier, in multi mode: the frozen short names its owner, not
    // "ambiguous" with the longer one that extends it.
    try f.run(&.{ "show", "--json", "0123456789D", "0123456789DB" });
    var q = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer q.deinit();
    try testing.expectEqualStrings("exact owner", q.value.array.items[0].object.get("title").?.string);
    try testing.expectEqualStrings("longer short", q.value.array.items[1].object.get("title").?.string);
}

test "show: an ambiguous row lists only the candidates that made it ambiguous, capped with a total" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    var i: usize = 0;
    while (i < 25) : (i += 1) {
        var t: [ulid.len]u8 = ("0123456789ABCDEFGHJKMNPQR0").*;
        t[ulid.len - 1] = "0123456789ABCDEFGHJKMNPQR"[i];
        t[ulid.len - 2] = 'A';
        const id = try ulid.parse(&t);
        try f.store.append(.{ .add = .{ .id = id, .title = "twin" } });
    }
    try testing.expectEqual(@as(anyerror, error.AmbiguousId), f.runExpectErr(&.{ "show", "--json", "--id", "012345" }));
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    const row = p.value.array.items[0].object;
    try testing.expectEqual(@as(usize, 20), row.get("candidates").?.array.items.len);
    try testing.expectEqual(@as(i64, 25), row.get("candidates_total").?.integer);
    try testing.expectEqual(@as(anyerror, error.AmbiguousId), f.runExpectErr(&.{ "show", "012345", "012345" }));
    try testing.expect(std.mem.find(u8, f.out.items, "... and 5 more") != null);
}

test "CRLF bodies slice like LF ones: no stray \\r in --tail/--head/--match, text or JSON" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "crlf", .body = "one\r\ntwo\r\n\r\nheld three\r\nfour\r\n" } });

    try f.run(&.{ "show", &a.text, "--tail", "1", "--json" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqualStrings("four", p.value.object.get("body").?.string);
    try f.run(&.{ "show", &a.text, "--head", "2" });
    try testing.expect(std.mem.findScalar(u8, f.out.items, '\r') == null);
    try testing.expect(std.mem.find(u8, f.out.items, "  one\n  two\n") != null);
    try f.run(&.{ "show", &a.text, "--match", "held", "--json" });
    var m = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer m.deinit();
    try testing.expectEqualStrings("held three\nfour", m.value.object.get("body").?.string);
    // A head/tail slice that cuts nothing still drops the trailing newline;
    // an unsliced body is byte-exact.
    try f.run(&.{ "show", &a.text, "--tail", "99", "--json" });
    var t = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer t.deinit();
    try testing.expect(!std.mem.endsWith(u8, t.value.object.get("body").?.string, "\n"));
    try testing.expect(t.value.object.get("body_elided") == null);
    try f.run(&.{ "show", &a.text, "--json" });
    var full = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer full.deinit();
    try testing.expect(std.mem.endsWith(u8, full.value.object.get("body").?.string, "\r\n"));
}

test "show --id <id>: the flag form forces the resolution array even for one id" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task" } });
    try f.run(&.{ "show", "--json", "--id", &a.text });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.value.array.items.len);
    try testing.expectEqualStrings("live", p.value.array.items[0].object.get("resolution").?.string);
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", "--id", &a.text, "--body" }));
}

test "sabotage pins: OOM leaves the output intact, trailing CRLF runs trim, stdin read failure is exit 3, --fields refuses both count flags" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try f.store.append(.{ .add = .{ .id = a, .title = "first task", .body = "a\r\nb\r\n\r\n\r\n" } });

    // Edges, so rendering a row allocates (arcs, dependents) after its header is out.
    const arc = mintId();
    const dep = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "an arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = dep, .title = "dependent" } });
    try f.store.append(.{ .in = .{ .task = a, .arc = arc, .seq = 1 } });
    try f.store.append(.{ .dep = .{ .from = dep, .to = a } });

    // (a) After an out-of-memory failure, whatever was already written is still
    // there, byte for byte: a prefix of the full successful output, never
    // rewound or cleared by the failing id's classification.
    try f.run(&.{ "show", "--id", a.text[0..12], "--id", a.text[0..12], "--id", a.text[0..12] });
    const full = try alloc.dupe(u8, f.out.items);
    defer alloc.free(full);
    const real = f.c.gpa;
    defer f.c.gpa = real;
    var n: usize = 0;
    var kept_some = false;
    var prev_len: usize = 0;
    while (n < 400) : (n += 1) {
        var failing = std.testing.FailingAllocator.init(real, .{ .fail_index = n });
        f.c.gpa = failing.allocator();
        f.out.clearRetainingCapacity();
        f.warn.clearRetainingCapacity();
        f.c.run(&.{ "show", "--id", a.text[0..12], "--id", a.text[0..12], "--id", a.text[0..12] }) catch |e| {
            try testing.expectEqual(@as(anyerror, error.OutOfMemory), e);
            try testing.expect(std.mem.startsWith(u8, full, f.out.items));
            // A later failure point has written at least as much: a drop means
            // something rewound or cleared the output on the error path.
            try testing.expect(f.out.items.len >= prev_len);
            prev_len = f.out.items.len;
            if (f.out.items.len > 1) kept_some = true;
        };
    }
    f.c.gpa = real;
    try testing.expect(kept_some);

    // (b) A body ending in several CRLF blank lines: --tail 1 is the last real line.
    try f.run(&.{ "show", &a.text, "--tail", "1", "--json" });
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    try testing.expectEqualStrings("b", p.value.object.get("body").?.string);

    // (c) A stdin that cannot be read (a write-only handle) is StdinReadFailed:
    // exit 3, a clean message, never a usage error.
    try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(error.StdinReadFailed));
    try testing.expect(cli.hasCleanMessage(error.StdinReadFailed));
    const wo = try f.tmp.dir.createFile(io, "wo.txt", .{});
    defer wo.close(io);
    f.c.stdin = wo;
    defer f.c.stdin = null;
    try testing.expectEqual(@as(anyerror, error.StdinReadFailed), f.runExpectErr(&.{ "show", "--ids", "-" }));
    try testing.expect(std.mem.find(u8, f.out.items, "could not read stdin") != null);

    // (d) --fields with either count flag is refused, naming the one given.
    for ([_][]const u8{ "list", "next" }) |verb| {
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--json", "--count-by", "state", "--fields", "id" }));
        try testing.expect(std.mem.find(u8, f.out.items, "--fields and --count-by are mutually exclusive") != null);
        try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ verb, "--json", "--count", "--fields", "id" }));
        try testing.expect(std.mem.find(u8, f.out.items, "--fields and --count are mutually exclusive") != null);
    }
}

test "show: compacted-side ambiguity lists the compacted candidates; one bare id refuses resolution-row keys; one fold per multi-id call" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const g1 = try ulid.parse("0123456789ABCDEFGHJKMNPQRS");
    const g2 = try ulid.parse("0123456789ABCEFGHJKMNPQRST");
    try f.store.append(.{ .add = .{ .id = g1, .title = "gone one", .short = "0123456789AB" } });
    try f.store.append(.{ .add = .{ .id = g2, .title = "gone two", .short = "0123456789ABC" } });
    try f.store.append(.{ .setState = .{ .id = g1, .state = .archived } });
    try f.store.append(.{ .setState = .{ .id = g2, .state = .archived } });
    const live = mintId();
    try f.store.append(.{ .add = .{ .id = live, .title = "still live" } });
    try f.run(&.{"compact"});
    try f.reopen();

    // (e) Only tombstones match "012345678": the ambiguity is on the compacted
    // side, and the candidates are exactly those two, marked compacted.
    try testing.expectEqual(@as(anyerror, error.AmbiguousId), f.runExpectErr(&.{ "show", "--json", "--id", "012345678" }));
    var p = try std.json.parseFromSlice(std.json.Value, alloc, f.out.items, .{});
    defer p.deinit();
    const row = p.value.array.items[0].object;
    try testing.expectEqualStrings("ambiguous", row.get("resolution").?.string);
    try testing.expectEqual(@as(i64, 2), row.get("candidates_total").?.integer);
    const cands = row.get("candidates").?.array.items;
    try testing.expectEqual(@as(usize, 2), cands.len);
    for (cands) |c| try testing.expect(c.object.get("compacted").?.bool);
    try testing.expectEqual(@as(anyerror, error.AmbiguousId), f.runExpectErr(&.{ "show", "012345678", &live.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "  compacted: ") != null);

    // Item 4: a single positional id has no resolution row, so those keys are
    // refused; the --id form accepts them.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "show", &live.text, "--json", "--fields", "query" }));
    try f.run(&.{ "show", "--id", &live.text, "--json", "--fields", "query" });

    // The shared fold: three rows, ONE effectiveRanks pass.
    const before = f.store.rank_folds;
    try f.run(&.{ "show", "--json", &live.text, &live.text, &live.text });
    try testing.expectEqual(@as(usize, 1), f.store.rank_folds - before);
}

test "read-only: a --dry-run that is another flag's VALUE is not a dry run (archive --out --dry-run)" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    f.c.read_only = true;
    for ([_][]const []const u8{
        &.{ "archive", "--out", "--dry-run" },
        &.{ "archive", "--word", "--dry-run" },
        &.{ "archive", "--tag", "--dry-run" },
        &.{ "archive", "--landed", "--dry-run" },
        &.{ "archive", "--arc", "--dry-run" },
    }) |argv| {
        const e = f.runExpectErr(argv);
        try testing.expectEqual(@as(anyerror, error.ReadOnly), e);
    }
    f.c.read_only = false;
    // Nothing was created, and the genuine preview is still a preview.
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "--dry-run", .{}));
    try f.run(&.{ "migrate-decisions", "--from-tag", "x", "--dry-run" });
    f.c.read_only = true;
    try f.run(&.{ "migrate-decisions", "--from-tag", "x", "--dry-run" });
    try testing.expectEqual(@as(anyerror, error.ReadOnly), f.runExpectErr(&.{ "migrate-decisions", "--from-tag", "--dry-run" }));
}

test "every verb's value_flags are among its flags" {
    for (cli.Cli.verbs) |v| {
        // A removed flag is refused, so it must not also be advertised as a live one.
        for (v.removed_flags) |rf| for (v.flags) |fl| try testing.expect(!std.mem.eql(u8, rf, fl));
        for (v.value_flags) |vf| {
            var found = false;
            for (v.flags) |fl| if (std.mem.eql(u8, fl, vf)) {
                found = true;
            };
            if (!found) {
                std.debug.print("{s}: value flag {s} is not in flags\n", .{ v.name, vf });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "rule pre-reads stdin only for the ruling position, not any bare `-`" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const raiser = mintId();
    try f.store.append(.{ .add = .{ .id = raiser, .title = "raiser" } });
    try f.run(&.{ "decision", "which way?", "--from", &raiser.text });
    const d = try tracker.ulid.parse(std.mem.trimEnd(u8, f.out.items, "\n"));
    try f.tmp.dir.writeFile(io, .{ .sub_path = "stdin.txt", .data = "unused\n" });
    const in = try f.tmp.dir.openFile(io, "stdin.txt", .{});
    defer in.close(io);
    f.c.stdin = in;
    // A `-` that is a flag's value is not the ruling.
    try testing.expectEqual(@as(anyerror, error.UsageError), f.runExpectErr(&.{ "rule", &d.text, "RULED: plain text.", "--by", "-" }));
    try testing.expect(f.c.stdin_pre == .none);
}

test "every flag of a verb with --dry-run is classified: value-taking ones are in value_flags (the dry-run bypass guard)" {
    // Booleans a --dry-run verb may have besides --dry-run itself. Adding a
    // flag to such a verb fails here until it is put in `value_flags` (if it
    // takes a value) or, deliberately, in this list (if it does not).
    const booleans = [_][]const u8{"--dry-run"};
    var seen: usize = 0;
    for (cli.Cli.verbs) |v| {
        var has_dry = false;
        for (v.flags) |fl| if (std.mem.eql(u8, fl, "--dry-run")) {
            has_dry = true;
        };
        if (!has_dry) continue;
        seen += 1;
        for (v.flags) |fl| {
            var is_bool = false;
            for (booleans) |b| if (std.mem.eql(u8, fl, b)) {
                is_bool = true;
            };
            var is_value = false;
            for (v.value_flags) |vf| if (std.mem.eql(u8, fl, vf)) {
                is_value = true;
            };
            if (!is_bool and !is_value) {
                std.debug.print("{s}: flag {s} is neither a known boolean nor in value_flags\n", .{ v.name, fl });
                return error.TestUnexpectedResult;
            }
        }
        // Every non-boolean MCP parameter's flag must be a value flag too.
        for (v.exposure.toolList()) |t| for (t.params) |p| {
            const flag = p.flag orelse continue;
            if (p.kind == .boolean) continue;
            var found = false;
            for (v.value_flags) |vf| if (std.mem.eql(u8, flag, vf)) {
                found = true;
            };
            if (!found) {
                std.debug.print("{s}: MCP param {s} ({s}) takes a value but is not in value_flags\n", .{ v.name, p.name, flag });
                return error.TestUnexpectedResult;
            }
        };
    }
    try testing.expect(seen >= 3); // archive, compact, migrate-decisions
}

test "lockless fs: reads work and warn, every writing verb refuses with exit 3 and writes nothing (01M8SBHFX)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = mintId();
    try f.store.append(.{ .add = .{ .id = t, .title = "kept" } });
    const log_before = try f.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
    defer alloc.free(log_before);

    f.store.deinit();
    f.store.* = Store.open(alloc, io, f.tmp.dir);
    f.store.force_lock_unsupported = true;
    try f.store.load();
    var w: std.ArrayList(u8) = .empty;
    defer w.deinit(alloc);
    try cli.appendLoadWarnings(alloc, f.store, &w);
    try testing.expect(std.mem.find(u8, w.items, "no file locks") != null);

    // Read-only verbs and dry runs still work.
    try f.run(&.{"list"});
    try testing.expect(std.mem.find(u8, f.out.items, "kept") != null);
    try f.run(&.{ "compact", "--dry-run" });

    const writes = [_][]const []const u8{
        &.{ "add", "new task" },
        &.{ "state", &t.text, "done" },
        &.{"compact"},
    };
    for (writes) |args| {
        const e = f.runExpectErr(args);
        try testing.expectEqual(@as(anyerror, error.LocksUnsupported), e);
        try testing.expectEqual(cli.ExitCode.unavailable, cli.exitCodeFor(e));
        try testing.expect(cli.hasCleanMessage(e));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "does not support file locks"));
        const now = try f.tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
        defer alloc.free(now);
        try testing.expectEqualStrings(log_before, now);
    }
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, ".tracker/snapshot.jsonl", .{}));
}

// ----------------------------------------------------------- tree forest (01M8SVXXY)

const JV = std.json.Value;

fn jsonStr(v: JV, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

/// First descendant (depth-first, `children` only) with this id, or null.
fn findNode(v: JV, id: []const u8) ?JV {
    if (std.mem.eql(u8, jsonStr(v, "id"), id)) return v;
    const kids = v.object.get("children") orelse return null;
    for (kids.array.items) |k| {
        if (findNode(k, id)) |n| return n;
    }
    return null;
}

fn forestNode(roots: []const JV, id: []const u8) ?JV {
    for (roots) |r| {
        if (findNode(r, id)) |n| return n;
    }
    return null;
}

/// Every non-`seen` arc node in the forest agrees with the store's own answers.
fn expectArcFactsParity(f: *Fixture, v: JV, seen_arcs: *usize) !void {
    if (v.object.get("arc") != null and v.object.get("seen") == null) {
        const id = (tracker.ulid.parse(jsonStr(v, "id")) catch unreachable);
        const pr = try f.store.arcProgress(id);
        try testing.expectEqual(@as(i64, @intCast(pr.done)), v.object.get("progress").?.object.get("done").?.integer);
        try testing.expectEqual(@as(i64, @intCast(pr.total)), v.object.get("progress").?.object.get("total").?.integer);
        try testing.expectEqual(try f.store.arcDrained(id), v.object.get("drained").?.bool);
        try testing.expectEqual(f.store.isStanding(id), v.object.get("standing").?.bool);
        seen_arcs.* += 1;
    }
    if (v.object.get("children")) |kids| {
        for (kids.array.items) |k| try expectArcFactsParity(f, k, seen_arcs);
    }
}

test "tree (no id): forest roots, in-nesting, needs-only arc stays a root, via/seq, facts match the store" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();

    const r1 = try addT(&f, "Root one", &.{});
    const r2 = try addT(&f, "Standing root", &.{});
    const r3 = try addT(&f, "Needs-only arc", &.{});
    const nested = try addT(&f, "Nested arc", &.{});
    for ([_]Ulid{ r1, r2, r3, nested }) |a| try f.store.append(.{ .arcDeclare = .{ .id = a, .declared = true } });
    try f.store.append(.{ .arcStanding = .{ .id = r2, .standing = true } });

    const m_done = try addT(&f, "member done", &.{});
    const m_open = try addT(&f, "member open", &.{});
    const m_parked = try addT(&f, "member parked", &.{"parked"});
    const m_dropped = try addT(&f, "member dropped", &.{});
    const pre = try addT(&f, "root's own prereq", &.{});
    const s_open = try addT(&f, "standing member", &.{});
    const n_open = try addT(&f, "nested member", &.{});
    try f.store.append(.{ .setState = .{ .id = m_done, .state = .done } });
    try f.store.append(.{ .setState = .{ .id = m_dropped, .state = .dropped } });
    try f.store.append(.{ .in = .{ .task = m_done, .arc = r1, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = m_open, .arc = r1, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = m_parked, .arc = r1, .seq = 2 } });
    try f.store.append(.{ .in = .{ .task = m_dropped, .arc = r1, .seq = 3 } });
    try f.store.append(.{ .in = .{ .task = nested, .arc = r1, .seq = 4 } });
    try f.store.append(.{ .in = .{ .task = n_open, .arc = nested, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = s_open, .arc = r2, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = r1, .to = pre } });
    // r3 is reachable from r1's member ONLY through needs: it must stay a root.
    try f.store.append(.{ .dep = .{ .from = m_open, .to = r3 } });

    try f.run(&.{ "tree", "--json" });
    const parsed = try std.json.parseFromSlice(JV, alloc, f.out.items, .{});
    defer parsed.deinit();
    const roots = parsed.value.object.get("roots").?.array.items;

    // Exactly the three parentless arcs, in (priority, id) order; `nested` is not one.
    try testing.expectEqual(@as(usize, 3), roots.len);
    try testing.expectEqualStrings(&r1.text, jsonStr(roots[0], "id"));
    try testing.expectEqualStrings(&r2.text, jsonStr(roots[1], "id"));
    try testing.expectEqualStrings(&r3.text, jsonStr(roots[2], "id"));
    try testing.expect(roots[0].object.get("via") == null);

    // Parity with Store.arcDrained / arcProgress / isStanding on every expanded arc.
    var n_arcs: usize = 0;
    for (roots) |r| try expectArcFactsParity(&f, r, &n_arcs);
    try testing.expectEqual(@as(usize, 4), n_arcs);

    // Pin concrete numbers too, so parity can't pass by both sides being wrong:
    // r1's direct non-parked members: done, open, dropped, nested = 4, of which 2
    // satisfy a prereq (done, dropped).
    const r1n = roots[0].object;
    try testing.expectEqual(@as(i64, 2), r1n.get("progress").?.object.get("done").?.integer);
    try testing.expectEqual(@as(i64, 4), r1n.get("progress").?.object.get("total").?.integer);
    try testing.expect(!r1n.get("drained").?.bool);
    try testing.expect(!r1n.get("standing").?.bool);
    try testing.expectEqual(@as(i64, 0), r1n.get("compacted_count").?.integer);
    try testing.expectEqual(@as(usize, 0), r1n.get("parents").?.array.items.len);
    try testing.expect(roots[1].object.get("standing").?.bool);

    // Nesting by `in`: a child of r1 with via "in", its seq, and parents [r1].
    const nn = findNode(roots[0], &nested.text).?;
    try testing.expectEqualStrings("in", jsonStr(nn, "via"));
    try testing.expectEqual(@as(i64, 4), nn.object.get("seq").?.integer);
    try testing.expectEqual(@as(usize, 1), nn.object.get("parents").?.array.items.len);
    try testing.expectEqualStrings(&r1.text, nn.object.get("parents").?.array.items[0].string);
    try testing.expect(findNode(nn, &n_open.text) != null);

    // via tags: members "in" with seq; the root's own prereq "needs" with no seq.
    const mo = findNode(roots[0], &m_open.text).?;
    try testing.expectEqualStrings("in", jsonStr(mo, "via"));
    try testing.expectEqual(@as(i64, 1), mo.object.get("seq").?.integer);
    var pre_via: ?[]const u8 = null;
    for (roots[0].object.get("children").?.array.items) |k| {
        if (std.mem.eql(u8, jsonStr(k, "id"), &pre.text)) {
            pre_via = jsonStr(k, "via");
            try testing.expect(k.object.get("seq") == null);
        }
    }
    try testing.expectEqualStrings("needs", pre_via.?);

    // The needs-reached arc is a reference under m_open (seen, via needs), not nested there.
    var saw_ref = false;
    for (mo.object.get("children").?.array.items) |k| {
        if (std.mem.eql(u8, jsonStr(k, "id"), &r3.text)) {
            saw_ref = true;
            try testing.expectEqualStrings("needs", jsonStr(k, "via"));
            try testing.expect(k.object.get("seen").?.bool);
            try testing.expect(k.object.get("children") == null);
        }
    }
    try testing.expect(saw_ref);

    // Text form: one block per root, nested arc shown, progress suffix.
    try f.run(&.{"tree"});
    try testing.expect(std.mem.find(u8, f.out.items, "Root one  (2/4)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Standing root  (0/1, standing)") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "Needs-only arc") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "nested member") != null);
}

test "tree (no id): an `in` cycle with no root still surfaces every arc, once expanded" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    const lone = mintId();
    try support.writeRawFile(f.tmp.dir, "log.jsonl", &.{
        .{ .add = .{ .id = a, .title = "cyc A" } },
        .{ .add = .{ .id = b, .title = "cyc B" } },
        .{ .add = .{ .id = c, .title = "hangs off A" } },
        .{ .add = .{ .id = lone, .title = "independent" } },
        .{ .arcDeclare = .{ .id = a, .declared = true } },
        .{ .arcDeclare = .{ .id = b, .declared = true } },
        .{ .arcDeclare = .{ .id = c, .declared = true } },
        .{ .arcDeclare = .{ .id = lone, .declared = true } },
        .{ .in = .{ .task = a, .arc = b, .seq = 0 } },
        .{ .in = .{ .task = b, .arc = a, .seq = 0 } },
        .{ .in = .{ .task = c, .arc = a, .seq = 1 } },
    });
    try f.reopen();

    try f.run(&.{ "tree", "--json" });
    const parsed = try std.json.parseFromSlice(JV, alloc, f.out.items, .{});
    defer parsed.deinit();
    const roots = parsed.value.object.get("roots").?.array.items;
    // `lone` (a true root) first, then ONE representative for the cycle: the
    // first unreached arc in (priority, id) order, which is `a`.
    try testing.expectEqual(@as(usize, 2), roots.len);
    try testing.expectEqualStrings(&lone.text, jsonStr(roots[0], "id"));
    try testing.expectEqualStrings(&a.text, jsonStr(roots[1], "id"));
    for ([_]Ulid{ a, b, c, lone }) |id| {
        try testing.expect(forestNode(roots, &id.text) != null);
    }
    // The back edge to `a` (under b) is `seen`; b itself is expanded.
    const bn = findNode(roots[1], &b.text).?;
    var back_seen = false;
    for (bn.object.get("children").?.array.items) |k| {
        if (std.mem.eql(u8, jsonStr(k, "id"), &a.text)) back_seen = k.object.get("seen").?.bool;
    }
    try testing.expect(back_seen);
    // parents are the store's direct-`in` answer even inside a cycle.
    try testing.expectEqualStrings(&b.text, roots[1].object.get("parents").?.array.items[0].string);
    // Text form terminates and shows all of them.
    try f.run(&.{"tree"});
    try testing.expect(std.mem.find(u8, f.out.items, "cyc B") != null);
    try testing.expect(std.mem.find(u8, f.out.items, "hangs off A") != null);
}

test "tree --json: arc facts on `tree <id>`, compacted count after a real compact, plain tasks carry none" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const arc = mintId();
    const live = mintId();
    const plain_pre = mintId();
    const g1 = ulid.mintAt(io, 9_000_001);
    const g2 = ulid.mintAt(io, 9_500_001);
    try f.store.append(.{ .add = .{ .id = arc, .title = "Arc K" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try f.store.append(.{ .add = .{ .id = live, .title = "live K" } });
    try f.store.append(.{ .in = .{ .task = live, .arc = arc, .seq = 5 } });
    try f.store.append(.{ .add = .{ .id = plain_pre, .title = "prereq K" } });
    try f.store.append(.{ .dep = .{ .from = live, .to = plain_pre } });
    for ([_]Ulid{ g1, g2 }) |g| {
        try f.store.append(.{ .add = .{ .id = g, .title = "graduated K", .short = g.text[0..9] } });
        try f.store.append(.{ .in = .{ .task = g, .arc = arc, .seq = 0 } });
        try f.store.append(.{ .setState = .{ .id = g, .state = .archived } });
    }
    try f.run(&.{"compact"});
    try f.reopen();

    try f.run(&.{ "tree", &arc.text, "--json" });
    const one = try std.json.parseFromSlice(JV, alloc, f.out.items, .{});
    defer one.deinit();
    try testing.expect(one.value.object.get("arc").?.bool);
    try testing.expectEqual(@as(i64, 2), one.value.object.get("compacted_count").?.integer);
    try testing.expectEqual(@as(usize, 2), one.value.object.get("compacted_members").?.array.items.len);
    try testing.expectEqual(@as(i64, 1), one.value.object.get("progress").?.object.get("total").?.integer);
    const ln = findNode(one.value, &live.text).?;
    try testing.expectEqualStrings("in", jsonStr(ln, "via"));
    try testing.expectEqual(@as(i64, 5), ln.object.get("seq").?.integer);
    const pp = findNode(one.value, &plain_pre.text).?;
    try testing.expectEqualStrings("needs", jsonStr(pp, "via"));
    try testing.expect(pp.object.get("arc") == null);
    try testing.expect(pp.object.get("seq") == null);

    // The forest reports the same count, from one tombstone pass.
    try f.run(&.{ "tree", "--json" });
    const fo = try std.json.parseFromSlice(JV, alloc, f.out.items, .{});
    defer fo.deinit();
    const roots = fo.value.object.get("roots").?.array.items;
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqual(@as(i64, 2), roots[0].object.get("compacted_count").?.integer);
    // Forest nodes carry the count only, not the member list.
    try testing.expect(roots[0].object.get("compacted_members") == null);
}

test "tree (no id): a cycle's higher-priority descendant never becomes the root over the cycle" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    try support.writeRawFile(f.tmp.dir, "log.jsonl", &.{
        .{ .add = .{ .id = a, .title = "cyc A" } },
        .{ .add = .{ .id = b, .title = "cyc B" } },
        .{ .add = .{ .id = c, .title = "outranking descendant" } },
        .{ .arcDeclare = .{ .id = a, .declared = true } },
        .{ .arcDeclare = .{ .id = b, .declared = true } },
        .{ .arcDeclare = .{ .id = c, .declared = true } },
        .{ .setPriority = .{ .id = c, .priority = -10 } },
        .{ .in = .{ .task = a, .arc = b, .seq = 0 } },
        .{ .in = .{ .task = b, .arc = a, .seq = 0 } },
        .{ .in = .{ .task = c, .arc = a, .seq = 1 } },
    });
    try f.reopen();
    try f.run(&.{ "tree", "--json" });
    const parsed = try std.json.parseFromSlice(JV, alloc, f.out.items, .{});
    defer parsed.deinit();
    const roots = parsed.value.object.get("roots").?.array.items;
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings(&a.text, jsonStr(roots[0], "id"));
    const cn = findNode(roots[0], &c.text).?;
    try testing.expectEqualStrings("in", jsonStr(cn, "via"));
    try testing.expect(cn.object.get("seen") == null);
}

test "tree (no id): empty store prints nothing / {\"roots\":[]}; a forward needs-reference reads (below)" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    _ = try addT(&f, "plain task, no arcs", &.{});
    try f.run(&.{ "tree", "--json" });
    try testing.expectEqualStrings("{\"roots\":[]}\n", f.out.items);
    try f.run(&.{"tree"});
    try testing.expectEqualStrings("", f.out.items);

    // Forward reference: arc P (first in order) has a member needing arc Q,
    // which is a later root, so under P it is "below", not "seen".
    const p = try addT(&f, "Arc P", &.{});
    const q = try addT(&f, "Arc Q", &.{});
    try f.store.append(.{ .arcDeclare = .{ .id = p, .declared = true } });
    try f.store.append(.{ .arcDeclare = .{ .id = q, .declared = true } });
    const m = try addT(&f, "needs Q", &.{});
    try f.store.append(.{ .in = .{ .task = m, .arc = p, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = m, .to = q } });
    try f.run(&.{"tree"});
    try testing.expect(std.mem.find(u8, f.out.items, "Arc Q  (0/0) (\u{2193} below)") != null);
}

test "tree forest: a member that is another arc's prereq expands under both arcs; arcs expand once; decision flag" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a1 = try addT(&f, "Arc one", &.{});
    const a2 = try addT(&f, "Arc two", &.{});
    for ([_]Ulid{ a1, a2 }) |a| try f.store.append(.{ .arcDeclare = .{ .id = a, .declared = true } });
    const shared = try addT(&f, "shared member", &.{});
    const pre = try addT(&f, "shared prereq", &.{});
    const dec = try addT(&f, "a decision", &.{});
    try f.store.append(.{ .decisionDeclare = .{ .id = dec, .declared = true } });
    try f.store.append(.{ .in = .{ .task = shared, .arc = a1, .seq = 0 } });
    try f.store.append(.{ .in = .{ .task = shared, .arc = a2, .seq = 0 } });
    try f.store.append(.{ .dep = .{ .from = shared, .to = pre } });
    try f.store.append(.{ .dep = .{ .from = shared, .to = dec } });
    // a2 also needs a1: a needs-ref to an arc stays a `seen` reference.
    try f.store.append(.{ .dep = .{ .from = a2, .to = a1 } });

    try f.run(&.{ "tree", "--json" });
    // `shared` expands (carrying its prereq and the decision) under each arc.
    var n_pre: usize = 0;
    var it = std.mem.splitSequence(u8, f.out.items, "\"id\":\"");
    _ = it.next();
    while (it.next()) |chunk| {
        if (std.mem.startsWith(u8, chunk, &pre.text)) n_pre += 1;
    }
    try testing.expectEqual(@as(usize, 2), n_pre);
    // Each arc's own node expands exactly once: its id is followed by "children" before any "seen".
    for ([_]Ulid{ a1, a2 }) |a| {
        var n_full: usize = 0;
        var n_seen: usize = 0;
        var it2 = std.mem.splitSequence(u8, f.out.items, "\"id\":\"");
        _ = it2.next();
        while (it2.next()) |chunk| {
            if (!std.mem.startsWith(u8, chunk, &a.text)) continue;
            if (std.mem.find(u8, chunk, "\"children\":[") != null) n_full += 1 else n_seen += 1;
        }
        try testing.expectEqual(@as(usize, 1), n_full);
        // a1 is also a needs-ref under a2 (one `seen` node); nothing references a2.
        try testing.expectEqual(@as(usize, if (a.eql(a1)) 1 else 0), n_seen);
    }
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, "\"decision\":true"));
    try testing.expect(std.mem.find(u8, f.out.items, "\"seen\":true") != null);

    try f.run(&.{ "tree", &a1.text, "--json" });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "\"decision\":true"));
    try f.run(&.{ "tree", &pre.text, "--json" });
    try testing.expect(std.mem.find(u8, f.out.items, "\"decision\"") == null);

    try f.run(&.{"tree"});
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, "shared prereq"));
}

fn taskCount(f: *Fixture) !usize {
    var fresh = Store.open(testing.allocator, io, f.tmp.dir);
    defer fresh.deinit();
    try fresh.load();
    return fresh.tasks.count();
}

test "add: --in A --needs A is refused as a cycle with a message, and the log gets no half-built task" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const arc = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "the arc" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    const before = try support.logLen(f.tmp.dir);
    const n = f.store.tasks.count();

    try testing.expectEqual(cli.CliError.DependencyCycle, f.runExpectErr(&.{ "add", "T", "--in", &arc.text, "--needs", &arc.text }));
    try testing.expect(std.mem.find(u8, f.out.items, "would close a cycle") != null);
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try testing.expectEqual(n, f.store.tasks.count());
    try testing.expectEqual(@as(usize, 0), f.store.ins.items.len);
    try testing.expectEqual(n, try taskCount(&f));
}

test "add: a write fault mid-batch leaves the log and memory as they were" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const arc = mintId();
    const dep_on = mintId();
    try f.store.append(.{ .add = .{ .id = arc, .title = "the arc" } });
    try f.store.append(.{ .add = .{ .id = dep_on, .title = "prereq" } });
    try f.store.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    const before = try support.logLen(f.tmp.dir);
    const n = f.store.tasks.count();

    f.store.fault_after_bytes = 120;
    try testing.expectEqual(error.InjectedWriteFault, f.runExpectErr(&.{ "add", "T", "--in", &arc.text, "--needs", &dep_on.text, "--tag", "x" }));
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try testing.expectEqual(n, f.store.tasks.count());
    try testing.expectEqual(@as(usize, 0), f.store.needs.items.len);
    try testing.expectEqual(@as(usize, 0), f.store.ins.items.len);
    try testing.expectEqual(n, try taskCount(&f));
}

test "archive: a failed flip writes no changelog bullets and archives nothing" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    for ([_]Ulid{ a, b }) |id| {
        try f.store.append(.{ .add = .{ .id = id, .title = "done work" } });
        try f.store.append(.{ .setState = .{ .id = id, .state = .done } });
    }
    const before = try support.logLen(f.tmp.dir);

    f.store.fault_after_bytes = 60;
    try testing.expectEqual(error.InjectedWriteFault, f.runExpectErr(&.{ "archive", "--out", "CL.md" }));
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try testing.expectEqual(tracker.State.done, f.store.get(a).?.state);
    try testing.expectEqual(tracker.State.done, f.store.get(b).?.state);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "CL.md", .{}));

    // The same run, unfaulted, archives both (both flips in ONE write) and writes the changelog once.
    const writes = f.store.tail_writes;
    try f.run(&.{ "archive", "--out", "CL.md" });
    try testing.expectEqual(writes + 1, f.store.tail_writes);
    try testing.expectEqual(tracker.State.archived, f.store.get(b).?.state);
    try f.tmp.dir.access(io, "CL.md", .{});
}

// ------------------------------------------------- decode hardening (01M97108918)

test "invalid UTF-8 input is refused before any line is written: add, edit --title, --append-body via stdin, tags" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const t = try addT(&f, "fine", &.{});
    const before = try support.logLen(f.tmp.dir);

    try testing.expectEqual(cli.CliError.InvalidUtf8, f.runExpectErr(&.{ "add", "bad \xff title" }));
    try testing.expect(std.mem.find(u8, f.out.items, "title is not valid UTF-8") != null);
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(error.InvalidUtf8));
    try testing.expectEqual(cli.CliError.InvalidUtf8, f.runExpectErr(&.{ "add", "ok", "--tag", "t\xc3" }));
    try testing.expect(std.mem.find(u8, f.out.items, "tag is not valid UTF-8") != null);
    try testing.expectEqual(cli.CliError.InvalidUtf8, f.runExpectErr(&.{ "edit", &t.text, "--title", "\xfe" }));
    try testing.expectEqual(cli.CliError.InvalidUtf8, f.runExpectErr(&.{ "edit", &t.text, "--add-tag", "\xff" }));

    // A Latin-1 file piped to --append-body.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "stdin.txt", .data = "caf\xe9\n" });
    const in = try f.tmp.dir.openFile(io, "stdin.txt", .{});
    defer in.close(io);
    f.c.stdin = in;
    try testing.expectEqual(cli.CliError.InvalidUtf8, f.runExpectErr(&.{ "edit", &t.text, "--append-body", "-" }));
    try testing.expect(std.mem.find(u8, f.out.items, "body is not valid UTF-8") != null);

    try testing.expectEqual(before, try support.logLen(f.tmp.dir));
    try f.reopen(); // the store still loads
    try testing.expectEqual(@as(usize, 1), f.store.count());
}

test "a persisted short longer than a ULID, or not a prefix of its id, is dropped with a warning" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    try support.writeRawFile(f.tmp.dir, "log.jsonl", &.{
        .{ .add = .{ .id = a, .title = "A", .short = "01234567890123456789012345678901234567890" } },
        .{ .add = .{ .id = b, .title = "B", .short = "ZZZZZZZZ" } },
        .{ .add = .{ .id = c, .title = "C" } },
        .{ .setShort = .{ .id = c, .short = "" } },
    });
    try f.reopen();
    try testing.expectEqual(@as(usize, 3), f.store.bad_shorts.items.len);
    try testing.expect(f.store.get(a).?.short == null);
    try testing.expect(f.store.get(b).?.short == null);
    try testing.expect(f.store.get(c).?.short == null);
    var w: std.ArrayList(u8) = .empty;
    defer w.deinit(alloc);
    try cli.appendLoadWarnings(alloc, f.store, &w);
    try testing.expect(std.mem.find(u8, w.items, "ignoring the persisted short id") != null);
    var buf: [ulid.len]u8 = undefined;
    const s = try f.c.shortId(a, &buf);
    try testing.expect(s.len >= 6 and s.len <= ulid.len);
    try testing.expect(std.ascii.startsWithIgnoreCase(&a.text, s));
}

test "a persisted short that overflows shortId's buffer cannot reach it" {
    // Defence in depth: even a Task that somehow carries one prints computed.
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = try addT(&f, "A", &.{});
    f.store.tasks.getPtr(a.text).?.short = "01234567890123456789012345678901234567890";
    var buf: [ulid.len]u8 = undefined;
    const s = try f.c.shortId(a, &buf);
    try testing.expect(s.len <= ulid.len);
}

test "a wire ts outside the printable date range renders as ???? in show and log, never panics" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const a = mintId();
    try support.writeRawFile(f.tmp.dir, "log.jsonl", &.{
        .{ .add = .{ .id = a, .title = "A", .ts = -100_000_000_000_000_000 } },
        .{ .setTitle = .{ .id = a, .title = "A2", .ts = std.math.maxInt(i64) } },
        .{ .setState = .{ .id = a, .state = .claimed, .holder = "lane-1", .ts = -100_000_000_000_000_000 } },
    });
    try f.reopen();
    try f.run(&.{ "show", &a.text });
    try testing.expect(std.mem.find(u8, f.out.items, "????-??-?? ??:??:??") != null);
    try f.run(&.{"log"});
    try testing.expect(std.mem.find(u8, f.out.items, "????-??-?? ??:??:??") != null);
}

test "a log line with an out-of-range or missing semantic field fails the load with an error, not a panic" {
    const alloc = testing.allocator;
    var f = try Fixture.init(alloc);
    defer f.deinit();
    const id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    const lines = [_][]const u8{
        "{\"op\":\"setPriority\",\"id\":\"" ++ id ++ "\",\"priority\":5000000000}",
        "{\"op\":\"in\",\"task\":\"" ++ id ++ "\",\"arc\":\"" ++ id ++ "\",\"seq\":5000000000}",
        "{\"op\":\"arcDeclare\",\"id\":\"" ++ id ++ "\"}",
    };
    inline for (lines) |line| {
        try f.tmp.dir.createDirPath(io, ".tracker");
        var sub = try f.tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line ++ "\n" });
        f.store.deinit();
        f.store.* = Store.open(alloc, io, f.tmp.dir);
        const e = f.store.load();
        try testing.expect(std.meta.isError(e));
    }
}

// ------------------------------------------------- held arcs (01MARVTBM)

/// Arc A (root held by h1) with member m1; unheld arc B with member m2; arc C
/// (held by h2) with cm; and p, a prerequisite of m1 and cm, so in A and C.
const HeldArcs = struct { a: Ulid, b: Ulid, c: Ulid, m1: Ulid, m2: Ulid, cm: Ulid, p: Ulid };

fn buildHeldArcs(f: *Fixture) !HeldArcs {
    var x: HeldArcs = undefined;
    inline for (.{ "a", "b", "c" }) |n| {
        @field(x, n) = try addT(f, "root " ++ n, &.{});
        try f.store.append(.{ .arcDeclare = .{ .id = @field(x, n), .declared = true } });
    }
    x.m1 = try addT(f, "member one", &.{});
    x.m2 = try addT(f, "member two", &.{});
    x.cm = try addT(f, "member cee", &.{});
    x.p = try addT(f, "shared prereq", &.{});
    try f.store.append(.{ .in = .{ .task = x.m1, .arc = x.a, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = x.m2, .arc = x.b, .seq = 1 } });
    try f.store.append(.{ .in = .{ .task = x.cm, .arc = x.c, .seq = 1 } });
    try f.store.append(.{ .dep = .{ .from = x.cm, .to = x.p } });
    try f.run(&.{ "state", &x.a.text, "claimed", "--holder", "h1" });
    try f.run(&.{ "state", &x.c.text, "claimed", "--holder", "h2" });
    return x;
}

/// The output line containing `needle`, or an error naming it.
fn lineWith(out: []const u8, needle: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |l| if (std.mem.find(u8, l, needle) != null) return l;
    std.debug.print("no line contains '{s}' in:\n{s}\n", .{ needle, out });
    return error.LineNotFound;
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, hay, needle) != null;
}

/// The `holder` of `task`'s `arcs[]` entry for `arc` in a `--json` array, or
/// null when the entry has none. Missing row or entry is an error.
fn arcEntryHolder(alloc: std.mem.Allocator, json: []const u8, task: Ulid, arc: Ulid) !?[]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
    for (v.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("id").?.string, &task.text)) continue;
        for (row.object.get("arcs").?.array.items) |e| {
            if (!std.mem.eql(u8, e.object.get("id").?.string, &arc.text)) continue;
            return if (e.object.get("holder")) |h| h.string else null;
        }
        return error.NoArcEntry;
    }
    return error.NoRow;
}

test "held arc: rows, arcs[] entries, tree nodes and the next tail name the holder; a release clears them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);

    for ([_][]const u8{ "next", "list" }) |verb| {
        try f.run(&.{ verb, "--json" });
        try testing.expectEqualStrings("h1", (try arcEntryHolder(arena.allocator(), f.out.items, x.m1, x.a)).?);
        try testing.expectEqual(@as(?[]const u8, null), try arcEntryHolder(arena.allocator(), f.out.items, x.m2, x.b));
        try testing.expect(!has(f.out.items, "are in held arcs"));
        try f.run(&.{verb});
        try testing.expect(has(try lineWith(f.out.items, "member one"), "held: h1"));
        try testing.expect(!has(try lineWith(f.out.items, "member two"), "held:"));
    }
    try f.run(&.{"next"});
    // p and m1 are ready and held; cm waits on p.
    var ab: [ulid.len]u8 = undefined;
    var cb: [ulid.len]u8 = undefined;
    const tail = try testing.allocator.print("2 ready task(s) are in held arcs: h1 ({s}) x1, h2 ({s}) x1\n", .{ try f.c.shortId(x.a, &ab), try f.c.shortId(x.c, &cb) });
    defer testing.allocator.free(tail);
    try testing.expect(std.mem.endsWith(u8, f.out.items, tail));
    // The tail counts the LISTED rows.
    try f.run(&.{ "next", "--arc", &x.b.text });
    try testing.expect(!has(f.out.items, "held"));

    try f.run(&.{ "tree", &x.a.text, "--json" });
    try testing.expect(has(f.out.items, "\"holder\":\"h1\""));
    try f.run(&.{ "tree", &x.b.text, "--json" });
    try testing.expect(!has(f.out.items, "\"holder\""));
    try f.run(&.{ "show", &x.m1.text, "--json" });
    try testing.expect(has(f.out.items, "\"holder\":\"h1\""));

    try f.run(&.{ "release", &x.a.text });
    try f.run(&.{ "next", "--json" });
    try testing.expectEqual(@as(?[]const u8, null), try arcEntryHolder(arena.allocator(), f.out.items, x.m1, x.a));
    try f.run(&.{"next"});
    try testing.expect(!has(try lineWith(f.out.items, "member one"), "held:"));
    try testing.expect(!has(f.out.items, "h1 ("));
}

test "held arc: a task filed or wired in after the claim is in it, by `in`, by needs, and in a dep-only arc" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);

    try f.run(&.{ "add", "late member", "--in", &x.a.text });
    const m4 = try addT(&f, "late reachable", &.{});
    try f.run(&.{ "dep", &x.m1.text, "--needs", &m4.text });
    try f.run(&.{"next"});
    try testing.expect(has(try lineWith(f.out.items, "late member"), "held: h1"));
    try testing.expect(has(try lineWith(f.out.items, "late reachable"), "held: h1"));

    // An arc with no `in` edge at all, its one task reached from the root.
    const d = try addT(&f, "root dep only", &.{});
    const dm = try addT(&f, "dep only task", &.{});
    try f.run(&.{ "dep", &d.text, "--needs", &dm.text });
    try f.run(&.{"next"}); // warms the index, so the declaration below must drop it
    try f.run(&.{ "arc", &d.text });
    try f.run(&.{ "state", &d.text, "claimed", "--holder", "h3" });
    try f.run(&.{"next"});
    try testing.expect(has(try lineWith(f.out.items, "dep only task"), "held: h3"));
    try testing.expectEqual(error.ArcHeld, f.runExpectErr(&.{ "state", &dm.text, "claimed", "--holder", "h1" }));
    try f.run(&.{ "next", "--count-by", "arc" });
    var db: [ulid.len]u8 = undefined;
    try testing.expect(has(f.out.items, try f.c.shortId(d, &db)));

    // A task in two held arcs lists both holders, sorted, once each.
    try f.run(&.{ "dep", &x.m1.text, "--needs", &x.p.text });
    try f.run(&.{"next"});
    try testing.expect(std.mem.endsWith(u8, try lineWith(f.out.items, "shared prereq"), "held: h1,h2"));
}

test "--unheld: next and list drop members of held arcs only; --count agrees; next says what it withheld" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);

    try f.run(&.{ "next", "--json" });
    try testing.expect(has(f.out.items, "member one") and has(f.out.items, "member two"));
    try f.run(&.{ "next", "--unheld", "--json" });
    try testing.expect(!has(f.out.items, "member one") and has(f.out.items, "member two"));
    try testing.expect(!has(f.out.items, "withheld"));

    try f.run(&.{ "next", "--unheld" });
    try testing.expect(!has(f.out.items, "member one") and has(f.out.items, "member two"));
    try testing.expect(has(f.out.items, "2 ready task(s) withheld by --unheld, in held arcs: h1 ("));
    // A page that fills early still counts every withheld row.
    const early = try addT(&f, "early free", &.{});
    try f.run(&.{ "edit", &early.text, "--priority", "1" });
    try f.run(&.{ "next", "--unheld", "--limit", "1" });
    try testing.expect(has(f.out.items, "early free") and !has(f.out.items, "member two"));
    try testing.expect(has(f.out.items, "2 ready task(s) withheld"));
    // Only rows that pass the other filters were withheld by this one.
    try f.run(&.{ "next", "--unheld", "member two" });
    try testing.expect(!has(f.out.items, "withheld"));

    try f.run(&.{ "next", "--count" });
    try testing.expectEqualStrings("4\n", f.out.items);
    try testing.expect(!has(f.warn.items, "held arcs"));
    try f.run(&.{ "next", "--unheld", "--count" });
    try testing.expectEqualStrings("2\n", f.out.items);
    try testing.expect(has(f.warn.items, "2 ready task(s) withheld by --unheld"));
    try f.run(&.{ "next", "--unheld", "--count", "--json" });
    try testing.expect(!has(f.warn.items, "withheld"));

    try f.run(&.{ "list", "--unheld" });
    for ([_][]const u8{ "root a", "root c", "member one", "member cee", "shared prereq" }) |t| try testing.expect(!has(f.out.items, t));
    for ([_][]const u8{ "root b", "member two", "early free" }) |t| try testing.expect(has(f.out.items, t));
    try f.run(&.{ "list", "--unheld", "--count" });
    try testing.expectEqualStrings("3\n", f.out.items);

    // Closing the root would end the hold, so the hypothetical says so too.
    try f.run(&.{ "next", "--unheld", "--if-done", &x.a.text });
    try testing.expect(has(f.out.items, "member one"));
}

test "--unheld: a compacted member of a held arc leaves the listing with the live ones" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);
    try f.run(&.{ "state", &x.m1.text, "dropped" });
    try f.run(&.{"compact"});
    try f.reopen();
    try f.run(&.{ "list", "--arc", &x.a.text, "--all", "--json" });
    try testing.expect(has(f.out.items, "member one"));
    try f.run(&.{ "list", "--arc", &x.a.text, "--all", "--json", "--unheld" });
    try testing.expectEqualStrings("[]\n", f.out.items);
}

test "held arc: a claim on a member by anyone else is refused; the holder, a shared arc and --despite-hold pass" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);
    try f.run(&.{ "dep", &x.m1.text, "--needs", &x.p.text }); // p is now in A (h1) and C (h2)
    const before = try support.logLen(f.tmp.dir);

    try testing.expectEqual(error.ArcHeld, f.runExpectErr(&.{ "state", &x.m1.text, "claimed", "--holder", "lane-9" }));
    try testing.expectEqual(cli.ExitCode.request, cli.exitCodeFor(error.ArcHeld));
    var ab: [ulid.len]u8 = undefined;
    for ([_][]const u8{ "arc_held", "root a", "held by h1", "--despite-hold", try f.c.shortId(x.a, &ab) }) |t|
        try testing.expect(has(f.out.items, t));
    try testing.expectEqual(tracker.State.open, f.store.get(x.m1).?.state);
    // Several ids: one refusal writes none, whichever side it is on.
    try testing.expectEqual(error.ArcHeld, f.runExpectErr(&.{ "state", &x.m2.text, &x.m1.text, "claimed", "--holder", "lane-9" }));
    try testing.expect(has(f.out.items, "1 of 2 refused; nothing written"));
    try testing.expectEqual(before, try support.logLen(f.tmp.dir));

    try f.run(&.{ "state", &x.m2.text, "claimed", "--holder", "lane-9" }); // an unheld arc
    try f.run(&.{ "state", &x.m1.text, "claimed", "--holder", "h1" });
    // p goes to whichever of its arcs' holders asks first.
    try f.run(&.{ "state", &x.p.text, "claimed", "--holder", "h2" });
    try testing.expectEqual(error.ClaimRequiresOpen, f.runExpectErr(&.{ "state", &x.p.text, "claimed", "--holder", "h1" }));
    try testing.expect(has(f.out.items, "already claimed by h2"));

    // A held root is a held task; a nested root inside a held arc is claimable.
    try testing.expectEqual(error.ClaimRequiresOpen, f.runExpectErr(&.{ "state", &x.a.text, "claimed", "--holder", "h9" }));
    try f.run(&.{ "in", &x.b.text, &x.a.text });
    try f.run(&.{ "state", &x.b.text, "claimed", "--holder", "h9" });

    // The override, in the one-id and the several-id form, and only for a claim.
    try testing.expectEqual(error.ArcHeld, f.runExpectErr(&.{ "state", &x.cm.text, "claimed", "--holder", "lane-9" }));
    try f.run(&.{ "state", &x.cm.text, "claimed", "--holder", "lane-9", "--despite-hold" });
    try testing.expectEqualStrings("lane-9", f.store.get(x.cm).?.holder.?);
    try f.run(&.{ "release", "--holder", "h2" });
    try f.run(&.{ "release", "--holder", "h1" });
    try f.run(&.{ "state", &x.a.text, "claimed", "--holder", "h1" });
    try f.run(&.{ "state", &x.m1.text, &x.p.text, "claimed", "--holder", "lane-9", "--despite-hold" });
    try testing.expectEqualStrings("lane-9", f.store.get(x.p).?.holder.?);
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "state", &x.m1.text, "done", "--despite-hold" }));
    try testing.expectEqual(error.UsageError, f.runExpectErr(&.{ "state", &x.m1.text, &x.p.text, "done", "--despite-hold" }));
    try testing.expectEqual(tracker.State.claimed, f.store.get(x.m1).?.state);
}

test "held arc: every other write on a member ignores the hold" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);
    try f.run(&.{ "edit", &x.m1.text, "--append-body", "a note" });
    try f.run(&.{ "dep", &x.m1.text, "--needs", &x.m2.text });
    try f.run(&.{ "in", &x.m1.text, &x.b.text });
    try f.run(&.{ "state", &x.m1.text, "blocked" });
    try f.run(&.{ "state", &x.m1.text, "open" });
    try f.run(&.{ "state", &x.m1.text, "submitted" });
    try f.run(&.{ "state", &x.m1.text, "done" });
    try testing.expectEqual(tracker.State.done, f.store.get(x.m1).?.state);
    try f.run(&.{ "state", &x.p.text, "dropped" });
}

test "held arc: a claimed root is no close-out prompt and meets no needs; released and drained it surfaces once" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const x = try buildHeldArcs(&f);
    const waiter = try addT(&f, "waits on the arc", &.{});
    try f.run(&.{ "dep", &waiter.text, "--needs", &x.a.text });
    try f.run(&.{ "state", &x.m1.text, "done" }); // drained
    try f.run(&.{"next"});
    try testing.expect(!has(f.out.items, "root a") and !has(f.out.items, "waits on the arc"));
    try f.run(&.{ "release", &x.a.text, "--holder", "h1" });
    try testing.expectEqual(tracker.State.open, f.store.get(x.a).?.state);
    try f.run(&.{"next"});
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out.items, "root a"));
    try testing.expect(!has(f.out.items, "waits on the arc"));
}

// -------------------------------------------- release by list (01MARVTDV)

/// t1..t3 held by h1, t4 by h2, t5 open.
fn buildLeases(f: *Fixture) ![5]Ulid {
    var t: [5]Ulid = undefined;
    for (&t, 0..) |*id, i| {
        id.* = try addT(f, "leased", &.{});
        if (i < 4) try f.store.append(.{ .setState = .{ .id = id.*, .state = .claimed, .holder = if (i < 3) "h1" else "h2" } });
    }
    return t;
}

fn logLines(f: *Fixture) !usize {
    const b = try support.logBytes(f.tmp.dir);
    defer testing.allocator.free(b);
    return std.mem.count(u8, b, "\n");
}

test "release by list: the named subset only, as one append; an open id is not_held and writes nothing" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const t = try buildLeases(&f);
    const lines = try logLines(&f);
    const writes = f.store.tail_writes;
    try f.run(&.{ "release", &t[0].text, &t[4].text, &t[1].text, &t[0].text, "--holder", "h1" });
    try testing.expectEqual(writes + 1, f.store.tail_writes);
    try testing.expectEqual(lines + 2, try logLines(&f));
    try testing.expectEqual(tracker.State.open, f.store.get(t[0]).?.state);
    try testing.expectEqual(tracker.State.open, f.store.get(t[1]).?.state);
    try testing.expectEqualStrings("h1", f.store.get(t[2]).?.holder.?);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out.items, "released from h1"));
    try testing.expect(has(f.out.items, "is open, not claimed"));
    try testing.expectEqualStrings("", f.warn.items);

    // The control for the one-write claim: single-id calls append one each.
    const t2 = try buildLeases(&f);
    const w2 = f.store.tail_writes;
    for (t2[0..2]) |id| try f.run(&.{ "release", &id.text, "--holder", "h1" });
    try testing.expectEqual(w2 + 2, f.store.tail_writes);

    // Nothing held at all: exit 0 and not a byte written.
    const len = try support.logLen(f.tmp.dir);
    try f.run(&.{ "release", &t[0].text, &t[4].text, "--holder", "h1" });
    try testing.expectEqual(len, try support.logLen(f.tmp.dir));
}

test "release by list: another holder's lease and an unknown id are reported, exit 1, and the rest still released" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const t = try buildLeases(&f);
    try testing.expectEqual(error.LeaseHolderMismatch, f.runExpectErr(&.{ "release", &t[3].text, &t[0].text, "--holder", "h1" }));
    try testing.expectEqual(tracker.State.open, f.store.get(t[0]).?.state);
    try testing.expectEqualStrings("h2", f.store.get(t[3]).?.holder.?);
    try testing.expect(has(f.warn.items, "held_by_other: held by h2, not h1"));
    try testing.expect(!has(f.out.items, "h2"));

    try testing.expectEqual(error.NoSuchId, f.runExpectErr(&.{ "release", "ZZZZZZZZ", &t[1].text, "--holder", "h1" }));
    try testing.expectEqual(tracker.State.open, f.store.get(t[1]).?.state);
    try testing.expect(has(f.warn.items, "'ZZZZZZZZ' unknown"));
    // `resolve`'s own message is folded into that line, not left on stdout.
    try testing.expect(!has(f.out.items, "ZZZZZZZZ"));
}

test "release by list: --json rows, for one id too; a compacted id is not_held" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const t = try buildLeases(&f);
    try f.run(&.{ "state", &t[4].text, "dropped" });
    try f.run(&.{"compact"});
    try f.reopen();
    try testing.expectEqual(error.LeaseHolderMismatch, f.runExpectErr(&.{ "release", &t[0].text, &t[3].text, &t[4].text, "ZZZZZZZZ", "--holder", "h1", "--json" }));
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, f.out.items, .{});
    defer v.deinit();
    const rows = v.value.array.items;
    try testing.expectEqual(@as(usize, 4), rows.len);
    for ([_][]const u8{ "released", "held_by_other", "not_held", "unknown" }, rows) |want, row|
        try testing.expectEqualStrings(want, row.object.get("result").?.string);
    try testing.expectEqualStrings("h2", rows[1].object.get("holder").?.string);
    try testing.expect(rows[0].object.get("holder") == null);
    try testing.expectEqualStrings(&t[4].text, rows[2].object.get("id").?.string);
    try testing.expectEqualStrings("ZZZZZZZZ", rows[3].object.get("id").?.string);
    try testing.expect(rows[3].object.get("short").? == .null);

    try f.run(&.{ "release", &t[1].text, "--holder", "h1", "--json" });
    try testing.expect(std.mem.startsWith(u8, f.out.items, "[{\"id\":") and has(f.out.items, "\"result\":\"released\""));
}

test "release by list: no --holder, or --json without ids, is a usage error that writes nothing" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const t = try buildLeases(&f);
    const len = try support.logLen(f.tmp.dir);
    for ([_][]const []const u8{
        &.{ "release", &t[0].text, &t[1].text },
        &.{ "release", &t[0].text, &t[1].text, "--holder", "" },
        &.{ "release", &t[0].text, "--json" },
        &.{ "release", "--holder", "h1", "--json" },
    }) |argv| try testing.expectEqual(error.UsageError, f.runExpectErr(argv));
    try testing.expectEqual(len, try support.logLen(f.tmp.dir));
}
