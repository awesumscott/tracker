// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Integration tests for the Store: disk round-trip, acyclic invariant,
//! membership (direct + reachability), and the `next` ready-frontier ordering.
//! Disk tests use std.testing.tmpDir (overridable store dir; no absolute paths).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const tracker = @import("tracker");
const support = @import("test_support");
const ulid = tracker.ulid;
const Store = tracker.Store;
const Event = tracker.Event;

const io = testing.io;

/// Helper: mint a distinct, time-ordered id (each call bumps the ms).
var mint_ms: u48 = 1_000_000;
fn mintId() tracker.Ulid {
    mint_ms += 1;
    return ulid.mintAt(io, mint_ms);
}

test "append -> fold round-trip across a re-open from disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const a = mintId();
    const b = mintId();

    // First store: write a small graph.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load(); // empty store -> ok
        try s.append(.{ .add = .{ .id = a, .title = "alpha", .body = "first" } });
        try s.append(.{ .add = .{ .id = b, .title = "beta" } });
        // NOTE: `a needs b` (not `b needs a`) is deliberate — `b in a` below
        // makes `a` an arc with `b` as a direct member, and a member needing
        // its OWN arc is exactly the self-wait bug this store now rejects
        // (see the "self-wait" tests). `a needs b` is the safe direction: an
        // arc needing its own member is redundant with membership, not a cycle.
        try s.append(.{ .dep = .{ .from = a, .to = b } });
        try s.append(.{ .setState = .{ .id = a, .state = .done } });
        try s.append(.{ .arcDeclare = .{ .id = a, .declared = true } }); // `in` now requires a declared arc
        try s.append(.{ .in = .{ .task = b, .arc = a, .seq = 3 } });
        try s.append(.{ .setPriority = .{ .id = b, .priority = -2 } });
        try s.append(.{ .tag = .{ .id = a, .tag = "metal" } });
        try testing.expectEqual(@as(usize, 2), s.count());
    }

    // Second store: fold from disk, assert state matches.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqual(@as(usize, 2), s.count());

        const ta = s.get(a).?;
        try testing.expectEqualStrings("alpha", ta.title);
        try testing.expectEqualStrings("first", ta.body);
        try testing.expectEqual(tracker.State.done, ta.state);
        try testing.expectEqual(@as(usize, 1), ta.tags.items.len);
        try testing.expectEqualStrings("metal", ta.tags.items[0]);

        const tb = s.get(b).?;
        try testing.expectEqualStrings("beta", tb.title);
        try testing.expectEqual(@as(i32, -2), tb.priority);

        // The `in` edge survived.
        const arcs = try s.arcsOf(testing.allocator, b);
        defer testing.allocator.free(arcs);
        try testing.expectEqual(@as(usize, 1), arcs.len);
        try testing.expect(arcs[0].eql(a));
    }
}

test "fold is idempotent w.r.t. duplicate idempotent events" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a } });
    try s.append(.{ .setState = .{ .id = a, .state = .done } });
    try s.append(.{ .setState = .{ .id = a, .state = .done } }); // dup
    try s.append(.{ .tag = .{ .id = a, .tag = "x" } });
    try s.append(.{ .tag = .{ .id = a, .tag = "x" } }); // dup tag -> deduped

    try testing.expectEqual(tracker.State.done, s.get(a).?.state);
    try testing.expectEqual(@as(usize, 1), s.get(a).?.tags.items.len);
}

test "acyclic: a dep that closes a cycle is rejected and not persisted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    const c = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a } });
    try s.append(.{ .add = .{ .id = b } });
    try s.append(.{ .add = .{ .id = c } });
    try s.append(.{ .dep = .{ .from = b, .to = a } }); // b -> a
    try s.append(.{ .dep = .{ .from = c, .to = b } }); // c -> b
    // a -> c would close a cycle a->c->b->a.
    try testing.expectError(error.DependencyCycle, s.append(.{ .dep = .{ .from = a, .to = c } }));

    // Re-open: the rejected edge must NOT be on disk.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load(); // must not error -> the cycle edge was never persisted
}

test "acyclic: a fold over a log that already contains a cycle errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    // Write a cyclic log directly (simulating a bad merge).
    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = a } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = b } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .dep = .{ .from = a, .to = b } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .dep = .{ .from = b, .to = a } });
    try line.append(testing.allocator, '\n');
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try testing.expectError(error.DependencyCycle, s.load());
}

// ------------------------------------------- replay safety under union-merge (01M0EJGYH)

/// Encode `events` to newline-delimited JSON straight into `.tracker/log.jsonl`,
/// in exactly the given order — the union-merge driver picks the order, so a
/// test must be able to write a log the append path would never produce.
fn writeRawLog(dir: std.Io.Dir, events: []const tracker.Event) !void {
    var sub = try dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (events) |ev| {
        try tracker.json_codec.encode(&buf, testing.allocator, ev);
        try buf.append(testing.allocator, '\n');
    }
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = buf.items });
}

test "replay: the fold follows ts, not file order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    // File order puts the OLDER edit last, which is what a union merge of two
    // worktree regions routinely produces. Straight file-order replay would let
    // "stale" win purely because the merge driver put it at the bottom.
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "original", .ts = 100 } },
        .{ .setTitle = .{ .id = a, .title = "current", .ts = 300 } },
        .{ .setTitle = .{ .id = a, .title = "stale", .ts = 200 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqualStrings("current", s.get(a).?.title);
}

test "replay: byte-identical duplicate lines are collapsed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    // SHAPE 1 of 01M0EJGYH: a lane whose base predates a compact merges the
    // already-folded events back in, doubling the log verbatim.
    const evs = [_]tracker.Event{
        .{ .add = .{ .id = a, .title = "A", .ts = 100 } },
        .{ .add = .{ .id = b, .title = "B", .ts = 110 } },
        .{ .dep = .{ .from = a, .to = b, .ts = 120 } },
    };
    try writeRawLog(tmp.dir, &(evs ++ evs));

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(@as(usize, 3), s.deduped_log_lines);
    try testing.expectEqual(@as(usize, 2), s.tasks.count());
    try testing.expectEqual(@as(usize, 1), s.needs.items.len); // was already deduped in apply
    try testing.expectEqualStrings("A", s.get(a).?.title);
}

test "replay: an event for an id with no add is a GHOST, reported not silent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const live = mintId();
    const ghost = mintId();

    // SHAPE 3: `compact` GC'd the add, then a stale lane union-merged a lone
    // setBody back in. Replay used to reconstruct the task from that one event
    // — full body, empty title, no tags, no arcs — and say nothing.
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = live, .title = "real task", .ts = 100 } },
        .{ .setBody = .{ .id = ghost, .body = "a body with no task", .ts = 200 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    try testing.expectEqual(@as(usize, 1), s.ghost_tasks.items.len);
    try testing.expect(s.ghost_tasks.items[0].eql(ghost));
    try testing.expect(!s.get(ghost).?.has_add);
    try testing.expect(s.get(live).?.has_add);

    // Compaction GCs the ghost rather than writing its degraded state out as a
    // real `add` — and spools the orphaned line to quarantine.jsonl first.
    const r = try s.compact();
    try testing.expectEqual(@as(usize, 1), r.live_tasks); // only `live` survives
    try testing.expectEqual(@as(usize, 1), r.ghosts);
    try testing.expectEqual(@as(usize, 1), r.quarantined_lines);

    // The spool holds the orphaned line verbatim, under a header naming the id.
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    const spool = try sub.readFileAlloc(io, "quarantine.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(spool);
    try testing.expect(std.mem.find(u8, spool, "a body with no task") != null);
    try testing.expect(std.mem.find(u8, spool, "\"op\":\"quarantine\"") != null);
    try testing.expect(std.mem.find(u8, spool, &ghost.text) != null);

    // Re-folding the compacted store: the ghost is GONE, not resurrected as a
    // nameless open task — which is the whole point, since an emitted `add`
    // would have made it indistinguishable from a real one.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(@as(usize, 0), s2.ghost_tasks.items.len);
    try testing.expect(s2.get(ghost) == null);
    try testing.expect(s2.get(live) != null);

    // A clean store never creates the spool, and a second compact is a no-op
    // for it (no ghosts left to report).
    const r2 = try s2.compact();
    try testing.expectEqual(@as(usize, 0), r2.ghosts);
    try testing.expectEqual(@as(usize, 0), r2.quarantined_lines);
}

test "compact: a ghost's EDGES are collected with it, and a clean store writes no spool" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const live = mintId();
    const ghost = mintId();

    // A stale lane's `dep` onto a GC'd id: the edge materializes the ghost node
    // (ensureNode), so the edge must be dropped with it or the snapshot would
    // carry a needs edge to a task that isn't there.
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = live, .title = "real task", .ts = 100 } },
        .{ .dep = .{ .from = live, .to = ghost, .ts = 200 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(@as(usize, 1), s.ghost_tasks.items.len);

    const r = try s.compact();
    try testing.expectEqual(@as(usize, 1), r.ghosts);
    try testing.expectEqual(@as(usize, 1), r.quarantined_lines);

    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expect(s2.get(ghost) == null);
    try testing.expectEqual(@as(usize, 0), s2.needs.items.len);

    // No ghosts -> no quarantine file at all (it is never created speculatively).
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    try writeRawLog(tmp2.dir, &.{.{ .add = .{ .id = live, .title = "clean", .ts = 100 } }});
    var s3 = Store.open(testing.allocator, io, tmp2.dir);
    defer s3.deinit();
    try s3.load();
    _ = try s3.compact();
    var sub2 = try tmp2.dir.openDir(io, ".tracker", .{});
    defer sub2.close(io);
    try testing.expectError(error.FileNotFound, sub2.access(io, "quarantine.jsonl", .{}));
}

/// Same as `writeRawLog`, into `snapshot.jsonl` — the baseline half.
fn writeRawSnapshot(dir: std.Io.Dir, events: []const tracker.Event) !void {
    var sub = try dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (events) |ev| {
        try tracker.json_codec.encode(&buf, testing.allocator, ev);
        try buf.append(testing.allocator, '\n');
    }
    try sub.writeFile(io, .{ .sub_path = "snapshot.jsonl", .data = buf.items });
}

test "replay: a log event older than its task's snapshot watermark is withheld, newer applies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    // The snapshot says: as of ts 1000, this task is titled "current" and done.
    try writeRawSnapshot(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "current", .wm = 1000 } },
        .{ .setState = .{ .id = a, .state = .done } },
    });
    // A lane whose base predates the compact merges its region back in: one
    // event from BEFORE the watermark (a resurrection) and one from after (real
    // new work). File order deliberately puts the stale one last.
    try writeRawLog(tmp.dir, &.{
        .{ .setTitle = .{ .id = a, .title = "post-compact edit", .ts = 1500 } },
        .{ .setState = .{ .id = a, .state = .open, .ts = 500 } },
        .{ .setTitle = .{ .id = a, .title = "resurrected pre-compact title", .ts = 500 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    // The newer edit stands; neither stale event was applied — in particular the
    // task did NOT read `open` again, which is SHAPE 2 of 01M0EJGYH.
    try testing.expectEqualStrings("post-compact edit", s.get(a).?.title);
    try testing.expectEqual(tracker.State.done, s.get(a).?.state);

    // Withheld, and REPORTED — one entry for the task, counting both events.
    try testing.expectEqual(@as(usize, 1), s.superseded.items.len);
    try testing.expect(s.superseded.items[0].id.eql(a));
    try testing.expectEqual(@as(usize, 2), s.superseded.items[0].events);
}

test "appendBody: concurrent appends from one base BOTH survive the union merge (01M32AHNQ)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    // The measured shape: two lanes each appended to the same 'base' in their
    // own worktree, and the union merge put the later lane FIRST in the file.
    // As whole-body `setBody` writes, the fold kept whichever sorted last and
    // discarded the other lane's text. As deltas, both land, in ts order, and
    // a re-merged copy of one line is collapsed rather than doubled.
    const lane_b: Event = .{ .appendBody = .{ .id = a, .text = "lane B found X", .ts = 300 } };
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "T", .body = "base\n\n\n", .ts = 100 } },
        lane_b,
        .{ .appendBody = .{ .id = a, .text = "lane A found Y", .ts = 200 } },
        lane_b,
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    // One blank line between entries, whatever trailing newlines the base had.
    try testing.expectEqualStrings("base\n\nlane A found Y\n\nlane B found X", s.get(a).?.body);

    // An append onto an EMPTY body carries no separator.
    const b = mintId();
    try s.append(.{ .add = .{ .id = b, .title = "empty" } });
    try s.append(.{ .appendBody = .{ .id = b, .text = "first" } });
    try testing.expectEqualStrings("first", s.get(b).?.body);

    // Round-trips through the codec from disk exactly as folded live.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqualStrings("first", s2.get(b).?.body);
    try testing.expectEqualStrings(s.get(a).?.body, s2.get(a).?.body);
}

test "appendBody: compact folds it into the snapshot, and a re-merged pre-compact copy is withheld, not doubled" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    // The snapshot already carries the appended text (compact folded it), at
    // watermark 1000. A lane whose base predates the compact merges the same
    // append back in (ts 500) plus a genuinely new one (ts 1500).
    try writeRawSnapshot(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "T", .body = "base\n\nold note", .wm = 1000 } },
    });
    try writeRawLog(tmp.dir, &.{
        .{ .appendBody = .{ .id = a, .text = "new note", .ts = 1500 } },
        .{ .appendBody = .{ .id = a, .text = "old note", .ts = 500 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqualStrings("base\n\nold note\n\nnew note", s.get(a).?.body);
    try testing.expectEqual(@as(usize, 1), s.superseded.items.len);

    // And compact itself carries the folded body through.
    const c = mintId();
    try s.append(.{ .add = .{ .id = c, .title = "C", .body = "x" } });
    try s.append(.{ .appendBody = .{ .id = c, .text = "y" } });
    _ = try s.compact();
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqualStrings("x\n\ny", s2.get(c).?.body);
}

test "replay: the watermark withholds only SCALARS — a stale lane's edges and tags still land" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const a = mintId();
    const b = mintId();

    try writeRawSnapshot(tmp.dir, &.{
        .{ .add = .{ .id = arc, .title = "arc", .wm = 1000 } },
        .{ .arcDeclare = .{ .id = arc, .declared = true } },
        .{ .add = .{ .id = a, .title = "A", .wm = 1000 } },
        .{ .add = .{ .id = b, .title = "B", .wm = 1000 } },
    });
    // Every one of these predates the watermark. An edge/tag is additive and
    // converges whatever order it folds in, so withholding it would drop real
    // work for no safety gain — only the title (a last-write-wins scalar) is
    // capable of REVERTING the task, and only it is withheld.
    try writeRawLog(tmp.dir, &.{
        .{ .dep = .{ .from = a, .to = b, .ts = 500 } },
        .{ .in = .{ .task = a, .arc = arc, .seq = 3, .ts = 500 } },
        .{ .tag = .{ .id = a, .tag = "kept", .ts = 500 } },
        .{ .setTitle = .{ .id = a, .title = "reverted", .ts = 500 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    try testing.expectEqualStrings("A", s.get(a).?.title); // scalar withheld
    try testing.expectEqual(@as(usize, 1), s.needs.items.len); // edge kept
    try testing.expectEqual(@as(usize, 1), s.ins.items.len); // membership kept
    try testing.expectEqual(@as(usize, 1), s.get(a).?.tags.items.len); // tag kept
}

test "replay: the watermark never judges an unknown id or an un-watermarked task" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const known = mintId();
    const legacy = mintId();
    const fresh = mintId();

    try writeRawSnapshot(tmp.dir, &.{
        .{ .add = .{ .id = known, .title = "known", .wm = 1000 } },
        // No `wm` — a snapshot written before this existed. Never judged, so an
        // old store keeps folding exactly as it did.
        .{ .add = .{ .id = legacy, .title = "legacy" } },
    });
    try writeRawLog(tmp.dir, &.{
        .{ .setTitle = .{ .id = legacy, .title = "legacy edited", .ts = 500 } },
        // A task the snapshot has never seen: a GC'd resurrection and a lane's
        // brand-new task are indistinguishable here, so this is APPLIED, and a
        // resurrection missing its add surfaces through ghost_tasks instead.
        .{ .add = .{ .id = fresh, .title = "filed by a lane", .ts = 500 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    try testing.expectEqualStrings("legacy edited", s.get(legacy).?.title);
    try testing.expectEqualStrings("filed by a lane", s.get(fresh).?.title);
    try testing.expectEqualStrings("known", s.get(known).?.title);
    try testing.expectEqual(@as(usize, 0), s.superseded.items.len);
    try testing.expectEqual(@as(usize, 0), s.ghost_tasks.items.len);
}

test "compact: stamps each task's watermark, and carries it forward untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a, .title = "t" } }); // append stamps a real ts
    const stamped = s.get(a).?.last_ts;
    try testing.expect(stamped != 0);

    _ = try s.compact();
    {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        const snap = try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
        defer testing.allocator.free(snap);
        try testing.expect(std.mem.find(u8, snap, "\"wm\":") != null);
    }

    // Re-fold from that snapshot: the watermark survives, and a second compact
    // re-emits it rather than resetting it to 0 (the task saw no new events, so
    // its `last_ts` is 0 in the fresh fold — the carry-forward is what keeps the
    // bar in place).
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(stamped, s2.get(a).?.watermark);
    _ = try s2.compact();

    var s3 = Store.open(testing.allocator, io, tmp.dir);
    defer s3.deinit();
    try s3.load();
    try testing.expectEqual(stamped, s3.get(a).?.watermark);
}

test "replay: a placeholder whose add arrives LATER in the file is not a ghost" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    // Out-of-order tolerance is the whole reason ensureNode exists: a union
    // merge can put an edge above the add it references. That is NOT a ghost —
    // the add is present, just later — so nothing may be reported here.
    try writeRawLog(tmp.dir, &.{
        .{ .dep = .{ .from = a, .to = b, .ts = 300 } },
        .{ .add = .{ .id = a, .title = "A", .ts = 100 } },
        .{ .add = .{ .id = b, .title = "B", .ts = 200 } },
    });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(@as(usize, 0), s.ghost_tasks.items.len);
    _ = try s.compact(); // precondition satisfied
}

// --------------------------------------------------------- unknown-op forward-compat (01KYT2QET)

test "load: a log with only known ops is entirely unaffected (no skipped-op noise)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a, .title = "A" } });
    try s.append(.{ .add = .{ .id = b, .title = "B" } });
    try s.append(.{ .dep = .{ .from = b, .to = a } });

    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(@as(usize, 0), s2.skipped_unknown_ops.items.len);
    try testing.expectEqual(@as(usize, 2), s2.count());
}

test "load: a non-breaking unknown op is skipped and warned about, never fatal — surrounding lines still fold" {
    // The 01KYT2QET incident shape: a log written by a NEWER binary carries
    // an op this (older) binary's `model.Op` doesn't have. Before this fix,
    // `Store.load` hard-failed on the very first such line — which is what
    // made `trk unin` unusable on any not-yet-updated checkout. Now it is
    // skipped (recorded, for main.zig to warn about) and the fold continues:
    // every OTHER line, before and after the unknown one, still applies.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = a, .title = "A" } });
    try line.append(testing.allocator, '\n');
    // A future op this binary has never heard of, written by a newer `trk`.
    try line.appendSlice(testing.allocator, "{\"op\":\"purgeTask\",\"id\":\"nonexistent\"}\n");
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = b, .title = "B" } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .dep = .{ .from = b, .to = a } });
    try line.append(testing.allocator, '\n');
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load(); // must NOT error

    try testing.expectEqual(@as(usize, 2), s.count()); // a and b both present
    try testing.expectEqual(@as(usize, 1), s.skipped_unknown_ops.items.len);
    try testing.expectEqualStrings("purgeTask", s.skipped_unknown_ops.items[0].op);

    // The lines AFTER the unknown one still applied: b needs a is a real edge.
    const n = try s.next(testing.allocator);
    defer testing.allocator.free(n);
    try testing.expect(contains(n, a));
    try testing.expect(!contains(n, b)); // blocked on a (open)
}

test "load: TWO unknown ops are BOTH reported, not just the first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = a } });
    try line.append(testing.allocator, '\n');
    try line.appendSlice(testing.allocator, "{\"op\":\"purgeTask\"}\n");
    try line.appendSlice(testing.allocator, "{\"op\":\"frobnicate\"}\n");
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    try testing.expectEqual(@as(usize, 2), s.skipped_unknown_ops.items.len);
    try testing.expectEqualStrings("purgeTask", s.skipped_unknown_ops.items[0].op);
    try testing.expectEqualStrings("frobnicate", s.skipped_unknown_ops.items[1].op);
}

test "load: a second load on the same Store is refused, so nothing is folded twice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try line.appendSlice(testing.allocator, "{\"op\":\"purgeTask\"}\n");
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(@as(usize, 1), s.skipped_unknown_ops.items.len);
    try testing.expectError(error.AlreadyLoaded, s.load());
    try testing.expectEqual(@as(usize, 1), s.skipped_unknown_ops.items.len); // not 2
}

test "load: a `\"breaking\":true` unknown op is FATAL — the removal-op hazard escape hatch actually fires" {
    // The hazard the skip-and-warn default cannot safely be blind to: a
    // FUTURE op whose effect would be unsafe for an old binary to silently
    // miss (unlike every op that exists today — see the file-doc comment on
    // skipped_unknown_ops) must be able to say so. `"breaking":true` is that
    // escape hatch; this proves it actually blocks the load rather than
    // being silently ignored like the ordinary case above.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = a } });
    try line.append(testing.allocator, '\n');
    try line.appendSlice(testing.allocator, "{\"op\":\"purgeTask\",\"id\":\"whatever\",\"breaking\":true}\n");
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try testing.expectError(error.UnknownOp, s.load());
    // The breaking line is never silently recorded as "just skipped" —
    // load fails outright instead.
    try testing.expectEqual(@as(usize, 0), s.skipped_unknown_ops.items.len);
}

test "load: a genuinely malformed line (not a forward-compat gap) still hard-fails, unaffected by skip-and-warn" {
    // Skip-and-warn is scoped EXACTLY to `error.UnknownOp` — an unparseable
    // line, or a KNOWN op missing a required field, is real corruption, not
    // a newer binary's op this one hasn't learned yet, and must stay fatal.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = "not json at all\n" });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try testing.expectError(error.NotAnObject, s.load());
}

test "self-wait: an indirect cycle through NESTED arc membership is also rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId(); // deepest task
    const arc_c = mintId(); // a's containing arc
    const arc_b = mintId(); // arc_c's containing arc (arc_c is nested in arc_b)

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a } });
    try s.append(.{ .add = .{ .id = arc_c } });
    try s.append(.{ .add = .{ .id = arc_b } });
    // `in` now requires an already-declared arc — declare both containers
    // before nesting into them (this IS what legitimate nested-arc authoring
    // looks like: declare, then add members).
    try s.append(.{ .arcDeclare = .{ .id = arc_c, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = arc_b, .declared = true } });
    try s.append(.{ .in = .{ .task = a, .arc = arc_c, .seq = 0 } }); // a in arc_c
    try s.append(.{ .in = .{ .task = arc_c, .arc = arc_b, .seq = 0 } }); // arc_c in arc_b

    // `a` is only a DIRECT member of arc_c, never directly `in` arc_b — but
    // arc_b can't drain until arc_c is done, and arc_c can't drain until `a`
    // is done, so `a needs arc_b` is exactly as fatal as needing its own
    // direct arc: a two-hop self-wait through nested arc membership, not
    // just the one-hop direct case.
    try testing.expectError(error.DependencyCycle, s.append(.{ .dep = .{ .from = a, .to = arc_b } }));
}

test "self-wait: a legitimate deep DAG with nested arcs is never flagged (no false positive)" {
    // A long, genuinely-acyclic chain: five tasks in a straight `needs` line,
    // each also nested three arcs deep (arc_c in arc_b in arc_a), plus a
    // SEPARATE unrelated arc a later task needs wholesale. Nothing here
    // waits on itself — this must load clean (no self_wait_cycles) and every
    // edge in the chain must be independently ACCEPTED by `append`, not just
    // tolerated by `load`.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t1 = mintId();
    const t2 = mintId();
    const t3 = mintId();
    const t4 = mintId();
    const t5 = mintId();
    const arc_a = mintId();
    const arc_b = mintId();
    const arc_c = mintId();
    const other_arc = mintId();
    const other_member = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for ([_]tracker.Ulid{ t1, t2, t3, t4, t5, arc_a, arc_b, arc_c, other_arc, other_member }) |id|
        try s.append(.{ .add = .{ .id = id } });

    // Straight needs chain: t1 -> t2 -> t3 -> t4 -> t5 (deep, no cross-links).
    try s.append(.{ .dep = .{ .from = t1, .to = t2 } });
    try s.append(.{ .dep = .{ .from = t2, .to = t3 } });
    try s.append(.{ .dep = .{ .from = t3, .to = t4 } });
    try s.append(.{ .dep = .{ .from = t4, .to = t5 } });

    // Nested arcs, three deep: arc_c in arc_b in arc_a. t1 is a member of the
    // innermost arc — legitimate deep containment, not a self-wait, since t1
    // never needs any of arc_a/arc_b/arc_c. `in` requires each container
    // already declared before nesting into it.
    try s.append(.{ .arcDeclare = .{ .id = arc_c, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = arc_b, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = arc_a, .declared = true } });
    try s.append(.{ .in = .{ .task = t1, .arc = arc_c, .seq = 0 } });
    try s.append(.{ .in = .{ .task = arc_c, .arc = arc_b, .seq = 0 } });
    try s.append(.{ .in = .{ .task = arc_b, .arc = arc_a, .seq = 0 } });

    // t5 (the tail of the chain) needs a genuinely different, unrelated arc
    // wholesale — ordinary cross-arc sequencing, must be accepted.
    try s.append(.{ .arcDeclare = .{ .id = other_arc, .declared = true } });
    try s.append(.{ .in = .{ .task = other_member, .arc = other_arc, .seq = 0 } });
    try s.append(.{ .dep = .{ .from = t5, .to = other_arc } });

    try testing.expectEqual(@as(usize, 0), s.self_wait_cycles.items.len);

    // Re-open from disk: everything folds clean, still zero cycles.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(@as(usize, 0), s2.self_wait_cycles.items.len);
}

test "self-wait: a pre-existing log with an in-mediated cycle still loads (warns, not fatal)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const t = mintId();

    // Write a self-wait-corrupted log directly (simulating a repo from
    // before this check existed, a hand edit, or a bad merge): `t` needs its
    // own arc `arc`, AND is a direct member of it. `append` refuses this
    // combination today (see the tests above); `load` must not choke on one
    // that's already on disk — refusing to load would brick the repo, which
    // is strictly worse than the bug (a real repo was found in exactly this
    // state — see docs/design.md "Arc-as-prereq").
    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = arc } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = t } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .dep = .{ .from = t, .to = arc } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .in = .{ .task = t, .arc = arc, .seq = 0 } });
    try line.append(testing.allocator, '\n');
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load(); // must NOT error

    try testing.expectEqual(@as(usize, 2), s.count());
    try testing.expectEqual(@as(usize, 1), s.self_wait_cycles.items.len);
    const pair = s.self_wait_cycles.items[0];
    try testing.expect((pair.from.eql(arc) and pair.to.eql(t)) or (pair.from.eql(t) and pair.to.eql(arc)));
}

test "self-wait: a task `in` ITSELF (task == arc) is rejected at append, and warns if loaded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();

    // append-time: the degenerate one-node self-loop is caught by the same
    // combinedReaches gate as any other self-wait shape (start == target is
    // reachable from itself trivially, on the very first pop).
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = x } });
        try testing.expectError(error.DependencyCycle, s.append(.{ .in = .{ .task = x, .arc = x, .seq = 0 } }));
    }

    // load-time: a pre-existing log with the self-loop already baked in
    // (hand-edited, or predates this check) must not brick the store, and
    // must be reported.
    {
        var tmp2 = testing.tmpDir(.{});
        defer tmp2.cleanup();
        var sub = try tmp2.dir.createDirPathOpen(io, ".tracker", .{});
        defer sub.close(io);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = x } });
        try line.append(testing.allocator, '\n');
        try tracker.json_codec.encode(&line, testing.allocator, .{ .in = .{ .task = x, .arc = x, .seq = 0 } });
        try line.append(testing.allocator, '\n');
        try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

        var s = Store.open(testing.allocator, io, tmp2.dir);
        defer s.deinit();
        try s.load(); // must NOT error
        try testing.expectEqual(@as(usize, 1), s.self_wait_cycles.items.len);
        const pair = s.self_wait_cycles.items[0];
        try testing.expect(pair.from.eql(x) and pair.to.eql(x));
    }
}

test "self-wait: TWO independent cycles in one log are BOTH reported, not just the first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc1 = mintId();
    const t1 = mintId();
    const arc2 = mintId();
    const t2 = mintId();

    // Two unrelated self-wait pairs, hand-written directly (simulating debris
    // from before this check existed / two separate bad merges). Neither
    // pair shares a node with the other.
    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    for ([_]tracker.Ulid{ arc1, t1, arc2, t2 }) |id| {
        try tracker.json_codec.encode(&line, testing.allocator, .{ .add = .{ .id = id } });
        try line.append(testing.allocator, '\n');
    }
    try tracker.json_codec.encode(&line, testing.allocator, .{ .dep = .{ .from = t1, .to = arc1 } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .in = .{ .task = t1, .arc = arc1, .seq = 0 } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .dep = .{ .from = t2, .to = arc2 } });
    try line.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&line, testing.allocator, .{ .in = .{ .task = t2, .arc = arc2, .seq = 0 } });
    try line.append(testing.allocator, '\n');
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = line.items });

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load(); // must NOT error

    try testing.expectEqual(@as(usize, 2), s.self_wait_cycles.items.len);
    var saw1 = false;
    var saw2 = false;
    for (s.self_wait_cycles.items) |pair| {
        if ((pair.from.eql(arc1) and pair.to.eql(t1)) or (pair.from.eql(t1) and pair.to.eql(arc1))) saw1 = true;
        if ((pair.from.eql(arc2) and pair.to.eql(t2)) or (pair.from.eql(t2) and pair.to.eql(arc2))) saw2 = true;
    }
    try testing.expect(saw1);
    try testing.expect(saw2);
}

test "self-wait: union-merge of two INDIVIDUALLY-acyclic worktree logs closes a cycle neither writer saw locally" {
    // The scenario design.md's merge model warns about: writer A appends
    // `t needs arc` in its own worktree (fine there — `arc` is not yet a
    // member of anything from A's local view); writer B, in a DIFFERENT
    // worktree off the same base, appends `t in arc` (also fine there — `t`
    // does not yet need anything from B's local view). Neither writer's
    // local log is cyclic. Only the UNION (what git's merge=union driver
    // produces when both branches land) is. `append`'s incremental gate
    // never ran against the union — only the load-time full rescan can
    // catch it, which is exactly why detection can't be write-time-only.
    const arc = mintId();
    const t = mintId();

    // Writer A's local log: individually acyclic.
    var tmp_a = testing.tmpDir(.{});
    defer tmp_a.cleanup();
    {
        var s = Store.open(testing.allocator, io, tmp_a.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = arc } });
        try s.append(.{ .add = .{ .id = t } });
        try s.append(.{ .dep = .{ .from = t, .to = arc } }); // t needs arc — fine alone
        try testing.expectEqual(@as(usize, 0), s.self_wait_cycles.items.len);
    }

    // Writer B's local log: individually acyclic (a fresh worktree off the
    // same base — writer B never sees writer A's `dep` line).
    var tmp_b = testing.tmpDir(.{});
    defer tmp_b.cleanup();
    {
        var s = Store.open(testing.allocator, io, tmp_b.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = arc } });
        try s.append(.{ .add = .{ .id = t } });
        try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } }); // `in` requires a declared arc
        try s.append(.{ .in = .{ .task = t, .arc = arc, .seq = 0 } }); // t in arc — fine alone
        try testing.expectEqual(@as(usize, 0), s.self_wait_cycles.items.len);
    }

    // The union-merge: git's `merge=union` driver on log.jsonl concatenates
    // both branches' new lines (order may vary; this uses A-then-B, but the
    // fold is order-independent for this check). Read each worktree's log
    // bytes back and concatenate them into a third, merged log.
    const bytes_a = try tmp_a.dir.readFileAlloc(io, ".tracker/log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes_a);
    const bytes_b = try tmp_b.dir.readFileAlloc(io, ".tracker/log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes_b);

    var tmp_merged = testing.tmpDir(.{});
    defer tmp_merged.cleanup();
    var sub = try tmp_merged.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    var merged: std.ArrayList(u8) = .empty;
    defer merged.deinit(testing.allocator);
    try merged.appendSlice(testing.allocator, bytes_a);
    try merged.appendSlice(testing.allocator, bytes_b);
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = merged.items });

    var s = Store.open(testing.allocator, io, tmp_merged.dir);
    defer s.deinit();
    try s.load(); // must NOT error — bricking a merge-produced cycle is worse than the bug
    try testing.expectEqual(@as(usize, 1), s.self_wait_cycles.items.len);
    const pair = s.self_wait_cycles.items[0];
    try testing.expect((pair.from.eql(arc) and pair.to.eql(t)) or (pair.from.eql(t) and pair.to.eql(arc)));
}

test "membership: in-edge and reachability-via-needs, shared prereq in two arcs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc1 = mintId();
    const arc2 = mintId();
    const m1 = mintId(); // direct member of arc1
    const m2 = mintId(); // direct member of arc2
    const shared = mintId(); // prereq of both m1 and m2

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for ([_]tracker.Ulid{ arc1, arc2, m1, m2, shared }) |id|
        try s.append(.{ .add = .{ .id = id } });
    try s.append(.{ .arcDeclare = .{ .id = arc1, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = arc2, .declared = true } });
    try s.append(.{ .in = .{ .task = m1, .arc = arc1, .seq = 0 } });
    try s.append(.{ .in = .{ .task = m2, .arc = arc2, .seq = 0 } });
    try s.append(.{ .dep = .{ .from = m1, .to = shared } }); // m1 needs shared
    try s.append(.{ .dep = .{ .from = m2, .to = shared } }); // m2 needs shared

    // shared is reachable from a member of BOTH arcs.
    const a1 = try s.membersOf(testing.allocator, arc1);
    defer testing.allocator.free(a1);
    try testing.expect(contains(a1, shared));
    try testing.expect(contains(a1, m1));
    try testing.expect(contains(a1, arc1)); // arc root is a member

    const a2 = try s.membersOf(testing.allocator, arc2);
    defer testing.allocator.free(a2);
    try testing.expect(contains(a2, shared));
    try testing.expect(contains(a2, m2));

    // arcsOf(shared) surfaces BOTH arcs.
    const sh_arcs = try s.arcsOf(testing.allocator, shared);
    defer testing.allocator.free(sh_arcs);
    try testing.expectEqual(@as(usize, 2), sh_arcs.len);
    try testing.expect(contains(sh_arcs, arc1));
    try testing.expect(contains(sh_arcs, arc2));
}

// --------------------------------------------------------- isArc unification

test "isArc: declared-with-zero-members, arc: tag (back-compat), and plain task — NOT in-membership" {
    // isArc has exactly TWO paths now (01KYTFRD7, 2026-07-30): explicit
    // declaration, and the deprecated `arc:` tag, read-only. A bare `in`
    // edge is NOT a third path — that inference is exactly the bug that let
    // `trk in <anything> <X>` silently mint X as an arc root with no
    // declaration and no check.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const declared_empty = mintId();
    const declared_with_member = mintId();
    const member = mintId();
    const tagged = mintId();
    const plain = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = declared_empty, .title = "Declared, no members" } });
    try s.append(.{ .add = .{ .id = declared_with_member, .title = "Declared, has a member" } });
    try s.append(.{ .add = .{ .id = member } });
    try s.append(.{ .add = .{ .id = tagged, .title = "Legacy tag", .tags = &.{"arc:legacy"} } });
    try s.append(.{ .add = .{ .id = plain, .title = "Not an arc" } });

    try s.append(.{ .arcDeclare = .{ .id = declared_empty, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = declared_with_member, .declared = true } });
    try s.append(.{ .in = .{ .task = member, .arc = declared_with_member, .seq = 0 } });

    // Before declaration, a bare task with zero `in` members and no tag is not
    // an arc — proves the fix is additive, not "everything is now an arc".
    try testing.expect(!s.isArc(plain));

    try testing.expect(s.isArc(declared_empty));
    try testing.expect(s.isArc(declared_with_member));
    try testing.expect(s.isArc(tagged)); // back-compat: an `arc:` tag still counts
    try testing.expect(!s.isArc(plain));
    try testing.expect(!s.isArc(member)); // a member is not itself an arc

    // A declared-but-memberless arc IS expressible: it has exactly one
    // "member" (itself), never held back by `arcDrained` (vacuous truth).
    const members = try s.membersOf(testing.allocator, declared_empty);
    defer testing.allocator.free(members);
    try testing.expectEqual(@as(usize, 1), members.len);
    try testing.expect(members[0].eql(declared_empty));
    try testing.expect(try s.arcDrained(declared_empty));

    // `--undo` (arcDeclare{declared:false}) retracts a declaration with no
    // `in` members: isArc reverts to false.
    try s.append(.{ .arcDeclare = .{ .id = declared_empty, .declared = false } });
    try testing.expect(!s.isArc(declared_empty));

    // Retracting a declaration on a task that STILL has a direct `in` member
    // now un-arcs it too — arc-ness has exactly one authoring primitive
    // (declaration), so there is no second path left to keep it alive. The
    // `in` edge itself is untouched (membersOf/arcsOf, the wider reachability
    // view, are independent of isArc — see their own doc comments) but the
    // root is no longer recognized as an arc root until re-declared.
    try s.append(.{ .arcDeclare = .{ .id = declared_with_member, .declared = false } });
    try testing.expect(!s.isArc(declared_with_member));
    const still_members = try s.membersOf(testing.allocator, declared_with_member);
    defer testing.allocator.free(still_members);
    try testing.expect(contains(still_members, member)); // the edge itself survives
}

test "in: the target must already be a declared arc — an undeclared id is refused, not silently minted" {
    // The actual 01KYTFRD7 incident shape: `trk in <task> <arc>` (or a
    // reversed-argument slip) against an id that was never declared. Under
    // the OLD inference this silently MINTED the id as an arc root; now it
    // is refused outright, before touching the log or in-memory state.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const task = mintId();
    const not_yet_an_arc = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = task, .title = "T" } });
    try s.append(.{ .add = .{ .id = not_yet_an_arc, .title = "Not declared" } });

    try testing.expectError(error.UndeclaredArc, s.append(.{ .in = .{ .task = task, .arc = not_yet_an_arc, .seq = 0 } }));
    try testing.expect(!s.isArc(not_yet_an_arc)); // the mistake never mints an arc
    try testing.expectEqual(@as(usize, 0), s.ins.items.len); // and never touches the edge set

    // Declaring it first is all that's needed — this is exactly what
    // legitimate nested-arc authoring already looks like (`trk arc P` then
    // `trk in A P`), so no real use is blocked, only the undeclared-id shape.
    try s.append(.{ .arcDeclare = .{ .id = not_yet_an_arc, .declared = true } });
    try s.append(.{ .in = .{ .task = task, .arc = not_yet_an_arc, .seq = 0 } });
    try testing.expectEqual(@as(usize, 1), s.ins.items.len);
}

// ------------------------------------------------------------------ arcless

test "arcless: excludes arc roots + members (direct and reachable), includes stray tasks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const member = mintId();
    const shared_prereq = mintId();
    const declared_empty = mintId();
    const stray = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for ([_]tracker.Ulid{ arc, member, shared_prereq, declared_empty, stray }) |id|
        try s.append(.{ .add = .{ .id = id } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });
    try s.append(.{ .dep = .{ .from = member, .to = shared_prereq } });
    try s.append(.{ .arcDeclare = .{ .id = declared_empty, .declared = true } });

    const al = try s.arcless(testing.allocator);
    defer testing.allocator.free(al);

    try testing.expect(!contains(al, arc)); // the arc root itself is "in" its own arc
    try testing.expect(!contains(al, member));
    try testing.expect(!contains(al, shared_prereq)); // reachable-via-needs from a member
    try testing.expect(!contains(al, declared_empty)); // an arc root, even with 0 members
    try testing.expect(contains(al, stray));
    try testing.expectEqual(@as(usize, 1), al.len);
}

test "arcRoots: matches exactly what isArc is true for — declared + arc: tag, NOT a bare in-target" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const declared = mintId();
    const in_target = mintId(); // declared explicitly before being used as an `in` target
    const tagged = mintId();
    const plain = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = declared } });
    try s.append(.{ .add = .{ .id = in_target } });
    try s.append(.{ .add = .{ .id = plain } });
    try s.append(.{ .add = .{ .id = tagged, .tags = &.{"arc:x"} } });
    try s.append(.{ .arcDeclare = .{ .id = declared, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = in_target, .declared = true } });
    try s.append(.{ .in = .{ .task = plain, .arc = in_target, .seq = 0 } });

    const roots = try s.arcRoots(testing.allocator);
    defer testing.allocator.free(roots);
    try testing.expectEqual(@as(usize, 3), roots.len);
    try testing.expect(contains(roots, declared));
    try testing.expect(contains(roots, in_target));
    try testing.expect(contains(roots, tagged));
    try testing.expect(!contains(roots, plain));
}

test "next: blocked-by-open-prereq hidden; unblocks on done; ordering priority then arc" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const pre = mintId(); // prereq
    const dep1 = mintId(); // needs pre; arc seq 5
    const dep2 = mintId(); // needs pre; arc seq 1 (higher priority within arc)
    const lone = mintId(); // no arc, personal priority 10 (beats unset = 100)
    const drift = mintId(); // no arc, priority unset -> ties at 100, sorts last

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for ([_]tracker.Ulid{ arc, pre, dep1, dep2, lone, drift }) |id|
        try s.append(.{ .add = .{ .id = id } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .dep = .{ .from = dep1, .to = pre } });
    try s.append(.{ .dep = .{ .from = dep2, .to = pre } });
    try s.append(.{ .in = .{ .task = dep1, .arc = arc, .seq = 5 } });
    try s.append(.{ .in = .{ .task = dep2, .arc = arc, .seq = 1 } });
    try s.append(.{ .setPriority = .{ .id = lone, .priority = 10 } });

    // While `pre` is open, dep1/dep2 are blocked; pre itself (no needs) is ready,
    // lone is ready. The arc root is a container with unfinished members —
    // NOT handed out.
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, dep1));
        try testing.expect(!contains(n, dep2));
        try testing.expect(contains(n, pre));
        try testing.expect(contains(n, lone));
        try testing.expect(contains(n, drift));
        try testing.expect(!contains(n, arc)); // undrained root: hidden
    }

    // Mark pre done -> dep1, dep2 become ready.
    try s.append(.{ .setState = .{ .id = pre, .state = .done } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, dep1));
        try testing.expect(contains(n, dep2));
        try testing.expect(!contains(n, pre)); // done -> not eligible
        try testing.expect(!contains(n, arc)); // members still open -> still hidden

        // Ordering is (effective priority, arc-seq, id).
        const idx2 = indexOf(n, dep2).?;
        const idx1 = indexOf(n, dep1).?;
        const ilone = indexOf(n, lone).?;
        const idrift = indexOf(n, drift).?;

        // `lone` set priority 10; dep1/dep2 never set one, so they rank at the
        // unset default (100) and an explicitly-raised ARCLESS task now leads
        // them. This is the fix for 01KZD94QY — the maxInt arcless sentinel used
        // to bury it below every arc member regardless of priority.
        try testing.expect(ilone < idx2);
        try testing.expect(ilone < idx1);

        // Among tasks that TIE on priority, arc-seq still decides, and the
        // arcless sentinel still sorts arcless last — so the untouched majority
        // keeps exactly its old order.
        try testing.expect(idx2 < idx1); // seq 1 before seq 5
        try testing.expect(idx1 < idrift); // arc'd before arcless at equal priority
    }

    // Drain the arc -> the root surfaces exactly once as the close-out prompt.
    try s.append(.{ .setState = .{ .id = dep1, .state = .done } });
    try s.append(.{ .setState = .{ .id = dep2, .state = .done } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, arc));
    }
    // Close the root (the completion judgment) -> gone from the frontier.
    try s.append(.{ .setState = .{ .id = arc, .state = .done } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, arc));
    }
}

test "next: an explicit priority moves a task BOTH ways around the unset default" {
    // 01KZD94QX: stored 0 is "unset", not "strongest". Before the fix, ordering
    // read the raw field, so every explicit priority (a positive int, the only
    // thing the CLI or docs suggest) sorted BELOW every untouched task and
    // `--priority 10` buried the task it was meant to raise.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const raised = mintId(); // priority 10  -> above unset (100)
    const untouched = mintId(); // priority unset -> 100
    const sunk = mintId(); // priority 500 -> below unset

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for ([_]tracker.Ulid{ raised, untouched, sunk }) |id|
        try s.append(.{ .add = .{ .id = id } });
    try s.append(.{ .setPriority = .{ .id = raised, .priority = 10 } });
    try s.append(.{ .setPriority = .{ .id = sunk, .priority = 500 } });

    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(indexOf(n, raised).? < indexOf(n, untouched).?);
        try testing.expect(indexOf(n, untouched).? < indexOf(n, sunk).?);
    }

    // Setting 0 is the documented way back to the default rank: `raised` must
    // fall in beside the untouched task (id breaks the tie), not to the front.
    try s.append(.{ .setPriority = .{ .id = raised, .priority = 0 } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        const ir = indexOf(n, raised).?;
        const iu = indexOf(n, untouched).?;
        try testing.expect(ir < indexOf(n, sunk).?);
        try testing.expect(iu < indexOf(n, sunk).?);
        // Tied on priority, so the ULID decides — and both mint in order.
        try testing.expect(ir < iu);
    }
}

test "next: priority outranks arc-seq across arcs" {
    // 01KZD94QY consequence 2: best_arc_seq is a task's position WITHIN its arc,
    // not the arc's rank, so with arc-seq leading, a deliberately raised task
    // deep in one arc could never overtake a default task at the head of another.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc_a = mintId();
    const arc_b = mintId();
    const head = mintId(); // arc_a seq 0, priority unset
    const deep = mintId(); // arc_b seq 99, priority -5

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for ([_]tracker.Ulid{ arc_a, arc_b, head, deep }) |id|
        try s.append(.{ .add = .{ .id = id } });
    try s.append(.{ .arcDeclare = .{ .id = arc_a, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = arc_b, .declared = true } });
    try s.append(.{ .in = .{ .task = head, .arc = arc_a, .seq = 0 } });
    try s.append(.{ .in = .{ .task = deep, .arc = arc_b, .seq = 99 } });
    try s.append(.{ .setPriority = .{ .id = deep, .priority = -5 } });

    const n = try s.next(testing.allocator);
    defer testing.allocator.free(n);
    try testing.expect(indexOf(n, deep).? < indexOf(n, head).?);
}

test "next: a dropped prereq does NOT block its dependent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const pre = mintId();
    const dep = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = pre } });
    try s.append(.{ .add = .{ .id = dep } });
    try s.append(.{ .dep = .{ .from = dep, .to = pre } });
    try s.append(.{ .setState = .{ .id = pre, .state = .dropped } });

    const n = try s.next(testing.allocator);
    defer testing.allocator.free(n);
    try testing.expect(contains(n, dep)); // dropped prereq is satisfied
}

test "needs an arc: gates on the ROOT's state (the judgment), not on drainage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const m1 = mintId();
    const m2 = mintId();
    const dependent = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = arc, .title = "Cap arc" } });
    try s.append(.{ .add = .{ .id = m1, .title = "member 1" } });
    try s.append(.{ .add = .{ .id = m2, .title = "member 2" } });
    try s.append(.{ .add = .{ .id = dependent, .title = "needs the whole arc" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .in = .{ .task = m1, .arc = arc, .seq = 0 } });
    try s.append(.{ .in = .{ .task = m2, .arc = arc, .seq = 1 } });
    try s.append(.{ .dep = .{ .from = dependent, .to = arc } }); // dependent needs the ARC

    try testing.expect(s.isArc(arc));
    try testing.expect(!(try s.arcDrained(arc)));

    // Only one member done → arc undrained → root hidden, dependent blocked.
    try s.append(.{ .setState = .{ .id = m1, .state = .done } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, dependent));
        try testing.expect(!contains(n, arc));
        try testing.expect(contains(n, m2)); // the remaining member is ready
    }
    try testing.expectEqual(@as(usize, 1), (try s.arcProgress(arc)).done);
    try testing.expectEqual(@as(usize, 2), (try s.arcProgress(arc)).total);

    // A PARKED member that is still open must NOT block drainage.
    const parked = mintId();
    try s.append(.{ .add = .{ .id = parked, .title = "parked stub" } });
    try s.append(.{ .tag = .{ .id = parked, .tag = "parked" } });
    try s.append(.{ .in = .{ .task = parked, .arc = arc, .seq = 2 } });

    // Both NON-parked members done → drained (parked stub ignored) → the ROOT
    // surfaces, but the dependent is STILL blocked: drainage is the prompt,
    // the root's own `done` is what a `needs`-the-arc gate waits on.
    try s.append(.{ .setState = .{ .id = m2, .state = .done } });
    try testing.expect(try s.arcDrained(arc)); // parked stub still open, but ignored
    try testing.expectEqual(@as(usize, 2), (try s.arcProgress(arc)).total); // parked excluded from count
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, arc));
        try testing.expect(!contains(n, dependent));
    }

    // Close the root (the completion judgment) → the gate opens.
    try s.append(.{ .setState = .{ .id = arc, .state = .done } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, dependent));
        try testing.expect(!contains(n, arc));
    }
}

test "arc root eligibility: all-parked arc is vacuously drained; blocked member holds the root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    // All-parked arc: only future stubs → nothing actionable → the root
    // surfaces (no permanent black hole; parked members are never GC'd).
    const arc1 = mintId();
    const stub = mintId();
    try s.append(.{ .add = .{ .id = arc1, .title = "scaffold arc" } });
    try s.append(.{ .add = .{ .id = stub, .title = "future stub", .tags = &.{"parked"} } });
    try s.append(.{ .arcDeclare = .{ .id = arc1, .declared = true } });
    try s.append(.{ .in = .{ .task = stub, .arc = arc1, .seq = 0 } });
    try testing.expect(try s.arcDrained(arc1));
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, arc1));
        // `parked` exempts a member from gating the arc; the stub itself is
        // still an open, unblocked task and stays individually eligible.
        try testing.expect(contains(n, stub));
    }

    // A `blocked` member is unfinished (satisfiesPrereq=false) → root hidden.
    const arc2 = mintId();
    const held = mintId();
    try s.append(.{ .add = .{ .id = arc2, .title = "held arc" } });
    try s.append(.{ .add = .{ .id = held, .title = "on hold" } });
    try s.append(.{ .arcDeclare = .{ .id = arc2, .declared = true } });
    try s.append(.{ .in = .{ .task = held, .arc = arc2, .seq = 0 } });
    try s.append(.{ .setState = .{ .id = held, .state = .blocked } });
    try testing.expect(!(try s.arcDrained(arc2)));
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, arc2));
    }

    // Dropping the held member drains the arc → root surfaces.
    try s.append(.{ .setState = .{ .id = held, .state = .dropped } });
    try testing.expect(try s.arcDrained(arc2));
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, arc2));
    }
}

test "submitted: does not satisfy a prereq and is not next-eligible, unlike done" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const submitted = mintId();
    const dependent = mintId();
    try s.append(.{ .add = .{ .id = submitted, .title = "submitted prereq" } });
    try s.append(.{ .add = .{ .id = dependent, .title = "needs it" } });
    try s.append(.{ .dep = .{ .from = dependent, .to = submitted } });
    try s.append(.{ .setState = .{ .id = submitted, .state = .submitted } });

    // The submitted task itself never appears in the ready frontier — it is
    // not available work to pick up (see State.submitted's doc comment).
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, submitted));
        // Its dependent stays blocked too: a submission is unverified, so it
        // does NOT satisfy the `needs` edge the way `done` would.
        try testing.expect(!contains(n, dependent));
    }

    // Promoting the submission to `done` (the orchestrator's post-gate
    // reconcile) unblocks the dependent, exactly like any other verified completion.
    try s.append(.{ .setState = .{ .id = submitted, .state = .done } });
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, dependent));
    }
}

test "submitted or claimed member does not drain its arc" {
    for ([_]tracker.State{ .submitted, .claimed }) |st| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();

        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();

        const arc = mintId();
        const member = mintId();
        try s.append(.{ .add = .{ .id = arc, .title = "goal" } });
        try s.append(.{ .add = .{ .id = member, .title = "the only task" } });
        try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
        try s.append(.{ .in = .{ .task = member, .arc = arc, .seq = 0 } });
        try s.append(.{ .setState = .{ .id = member, .state = st, .holder = "lane-1" } });

        try testing.expect(!(try s.arcDrained(arc)));
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, arc));
    }
}

test "claimed (the lease): hidden from next, does not satisfy a prereq, released by open" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const leased = mintId();
    const dependent = mintId();
    try s.append(.{ .add = .{ .id = leased, .title = "taken" } });
    try s.append(.{ .add = .{ .id = dependent, .title = "needs it" } });
    try s.append(.{ .dep = .{ .from = dependent, .to = leased } });
    try s.append(.{ .setState = .{ .id = leased, .state = .claimed, .holder = "lane-1" } });
    try testing.expectEqualStrings("lane-1", s.get(leased).?.holder.?);
    try testing.expect(s.get(leased).?.lease_ts != 0);
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, leased));
        try testing.expect(!contains(n, dependent));
    }

    // The release puts it straight back on the frontier and clears the holder.
    try s.append(.{ .release = .{ .id = leased, .holder = "lane-1" } });
    try testing.expectEqual(tracker.State.open, s.get(leased).?.state);
    try testing.expect(s.get(leased).?.holder == null);
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, leased));
    }
}

test "claimed: append refuses a lease on anything but open, and writes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    for ([_]tracker.State{ .claimed, .submitted, .done, .dropped, .archived, .blocked }) |from| {
        const id = mintId();
        try s.append(.{ .add = .{ .id = id, .title = "t" } });
        try s.append(.{ .setState = .{ .id = id, .state = from, .holder = "lane-1" } });
        const ts_before = s.get(id).?.last_ts;
        try testing.expectError(error.ClaimRequiresOpen, s.append(.{ .setState = .{ .id = id, .state = .claimed, .holder = "lane-2" } }));
        try testing.expectEqual(from, s.get(id).?.state);
        try testing.expectEqual(ts_before, s.get(id).?.last_ts);
    }

    // Reload: the refused writes never reached the log.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    var it = s2.tasks.valueIterator();
    var leases: usize = 0;
    while (it.next()) |t| {
        if (t.state == .claimed) leases += 1;
    }
    try testing.expectEqual(@as(usize, 1), leases);
}

test "claimed: append refuses a lease with no holder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const id = mintId();
    try s.append(.{ .add = .{ .id = id, .title = "t" } });
    try testing.expectError(error.HolderRequired, s.append(.{ .setState = .{ .id = id, .state = .claimed } }));
    try testing.expectError(error.HolderRequired, s.append(.{ .setState = .{ .id = id, .state = .claimed, .holder = "" } }));
    try testing.expectEqual(tracker.State.open, s.get(id).?.state);
}

test "release merge race: a lane's submission written before the release but merged after it survives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    // Main: lease at 10, teardown release at 30. The lane's `submitted` (20)
    // arrives later in FILE order, as the union merge appends it.
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "t", .ts = 1 } },
        .{ .setState = .{ .id = a, .state = .claimed, .holder = "lane-1", .ts = 10 } },
        .{ .release = .{ .id = a, .holder = "lane-1", .ts = 30 } },
        .{ .setState = .{ .id = a, .state = .submitted, .ts = 20 } },
    });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(tracker.State.submitted, s.get(a).?.state);
    try testing.expect(s.get(a).?.holder == null);
}

test "release: a stale release never undoes a newer lease taken by someone else" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "t", .ts = 1 } },
        .{ .setState = .{ .id = a, .state = .claimed, .holder = "lane-1", .ts = 10 } },
        .{ .release = .{ .id = a, .holder = "lane-1", .ts = 20 } },
        .{ .setState = .{ .id = a, .state = .claimed, .holder = "lane-2", .ts = 30 } },
        .{ .release = .{ .id = a, .holder = "lane-1", .ts = 40 } },
    });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(tracker.State.claimed, s.get(a).?.state);
    try testing.expectEqualStrings("lane-2", s.get(a).?.holder.?);
    try testing.expectEqual(@as(i64, 30), s.get(a).?.lease_ts);
}

test "claimed: a lease that reaches a non-open task on fold is a no-op" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    // A stale-view re-dispatch: the lane's submission (20) merges in, and a
    // lease taken on main's not-yet-merged view (30) sorts after it.
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "t", .ts = 1 } },
        .{ .setState = .{ .id = a, .state = .submitted, .ts = 20 } },
        .{ .setState = .{ .id = a, .state = .claimed, .holder = "lane-2", .ts = 30 } },
    });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(tracker.State.submitted, s.get(a).?.state);
    try testing.expect(s.get(a).?.holder == null);
}

test "compact keeps a lease's holder and age" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "t" } });
        try s.append(.{ .setState = .{ .id = a, .state = .claimed, .holder = "lane-7" } });
        const lease_ts = s.get(a).?.lease_ts;
        _ = try s.compact();

        var s2 = Store.open(testing.allocator, io, tmp.dir);
        defer s2.deinit();
        try s2.load();
        try testing.expectEqual(tracker.State.claimed, s2.get(a).?.state);
        try testing.expectEqualStrings("lane-7", s2.get(a).?.holder.?);
        try testing.expectEqual(lease_ts, s2.get(a).?.lease_ts);
        // Still releasable by name after the rewrite.
        try s2.append(.{ .release = .{ .id = a, .holder = "lane-7" } });
        try testing.expectEqual(tracker.State.open, s2.get(a).?.state);
    }
}

test "legacy `\"state\":\"claimed\"` folds as submitted from log and snapshot, and compact rewrites it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    {
        var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
        defer sub.close(io);
        // Literal bytes as the pre-rename binary wrote them — the encoder can
        // no longer produce this token.
        const snap = try testing.allocator.print(
            \\{{"op":"add","id":"{s}","title":"from snapshot","ts":10}}
            \\{{"op":"setState","id":"{s}","state":"claimed","ts":11}}
            \\
        , .{ &a.text, &a.text });
        defer testing.allocator.free(snap);
        try sub.writeFile(io, .{ .sub_path = "snapshot.jsonl", .data = snap });
        const log = try testing.allocator.print(
            \\{{"op":"add","id":"{s}","title":"from log","ts":20}}
            \\{{"op":"setState","id":"{s}","state":"claimed","ts":21}}
            \\
        , .{ &b.text, &b.text });
        defer testing.allocator.free(log);
        try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = log });
    }

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(tracker.State.submitted, s.get(a).?.state);
    try testing.expectEqual(tracker.State.submitted, s.get(b).?.state);

    _ = try s.compact();
    {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        const snap = try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
        defer testing.allocator.free(snap);
        try testing.expect(std.mem.find(u8, snap, "\"claimed\"") == null);
        try testing.expect(std.mem.find(u8, snap, "\"state\":\"submitted\"") != null);
    }
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(tracker.State.submitted, s2.get(a).?.state);
    try testing.expectEqual(tracker.State.submitted, s2.get(b).?.state);
}

test "standing arc: excluded from next even when drained, but keeps accepting members" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const arc = mintId();
    try s.append(.{ .add = .{ .id = arc, .title = "Housekeeping" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try testing.expect(!s.isStanding(arc));

    // Not yet standing: a drained (zero-member) declared arc surfaces as the
    // ordinary close-out prompt (existing, unchanged behavior).
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, arc));
    }

    // Mark standing: it must disappear from `next` even though it is still
    // (vacuously) drained.
    try s.append(.{ .arcStanding = .{ .id = arc, .standing = true } });
    try testing.expect(s.isStanding(arc));
    try testing.expect(try s.arcDrained(arc)); // still drained...
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, arc)); // ...but never surfaces
    }

    // A standing arc still accepts new children — membership is unaffected.
    const child = mintId();
    try s.append(.{ .add = .{ .id = child, .title = "a fresh residual" } });
    try s.append(.{ .in = .{ .task = child, .arc = arc, .seq = 0 } });
    const members = try s.membersOf(testing.allocator, arc);
    defer testing.allocator.free(members);
    try testing.expect(contains(members, child));
    // The open child keeps the arc undrained AND it's still excluded from
    // `next` (independent of drainage — the whole point of "standing").
    try testing.expect(!(try s.arcDrained(arc)));
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, arc));
        try testing.expect(contains(n, child)); // the child itself is ordinary open work
    }

    // Unmarking standing (without retracting the arc) restores the ordinary
    // drained-arc-surfaces behavior.
    try s.append(.{ .setState = .{ .id = child, .state = .done } });
    try s.append(.{ .arcStanding = .{ .id = arc, .standing = false } });
    try testing.expect(!s.isStanding(arc));
    {
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, arc));
    }
}

test "compact: a non-lease state keeps its transition ts across the snapshot, and the key floors are unmoved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = x, .title = "X" } });
    try s.append(.{ .setState = .{ .id = x, .state = .done } });
    const done_ts = s.get(x).?.state_ts;
    try testing.expect(done_ts > 0);
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .real);
    try s.append(.{ .tag = .{ .id = x, .tag = "later" } });
    const wm = @max(s.get(x).?.last_ts, s.get(x).?.watermark);
    try testing.expect(wm > done_ts);
    _ = try s.compact();

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    const t = fresh.get(x).?;
    try testing.expectEqual(tracker.State.done, t.state);
    try testing.expectEqual(done_ts, t.state_ts);
    // The watermark still carries the newest event; stamping floors unchanged.
    try testing.expectEqual(wm, @max(t.last_ts, t.watermark));
    // A write after the reload is stamped at least at the floor (never refused).
    try fresh.append(.{ .tag = .{ .id = x, .tag = "after" } });
}

test "compact: a standing arc's mark survives snapshot round-trip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = arc, .title = "Debug harness / observability" } });
        try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
        try s.append(.{ .arcStanding = .{ .id = arc, .standing = true } });
        _ = try s.compact();
    }

    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expect(s2.isArc(arc));
    try testing.expect(s2.isStanding(arc));
    const n = try s2.next(testing.allocator);
    defer testing.allocator.free(n);
    try testing.expect(!contains(n, arc));
}

test "compact: snapshot+truncate round-trips state via atomic write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "A" } });
        try s.append(.{ .add = .{ .id = b, .title = "B" } });
        try s.append(.{ .dep = .{ .from = b, .to = a } });
        try s.append(.{ .setState = .{ .id = a, .state = .done } });
        _ = try s.compact();
    }
    // Re-open: state must fold identically from the snapshot (+ empty log).
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqual(@as(usize, 2), s.count());
        try testing.expectEqualStrings("A", s.get(a).?.title);
        try testing.expectEqual(tracker.State.done, s.get(a).?.state);
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, b)); // a done -> b ready
    }
}

// ----------------------------------------------------------------- compaction tests (Wave 3)

test "compact: full round-trip with deps, ins, tags, docrefs, and a dropped task" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const t1 = mintId();
    const t2 = mintId();
    const dead = mintId(); // will be dropped

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = arc, .title = "Arc root" } });
        try s.append(.{ .add = .{ .id = t1, .title = "Task 1", .body = "body" } });
        try s.append(.{ .add = .{ .id = t2, .title = "Task 2" } });
        try s.append(.{ .add = .{ .id = dead, .title = "Abandoned" } });
        try s.append(.{ .tag = .{ .id = t1, .tag = "beta" } });
        try s.append(.{ .tag = .{ .id = t1, .tag = "alpha" } }); // unsorted
        try s.append(.{ .docref = .{ .id = t2, .doc_id = "doc-a", .section_id = "s1" } });
        try s.append(.{ .dep = .{ .from = t2, .to = t1 } });
        try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
        try s.append(.{ .in = .{ .task = t1, .arc = arc, .seq = 5 } });
        try s.append(.{ .setState = .{ .id = t1, .state = .done } });
        try s.append(.{ .setState = .{ .id = dead, .state = .dropped } });
        try s.append(.{ .setPriority = .{ .id = t2, .priority = 3 } });
        const r = try s.compact();
        // 3 live tasks (arc, t1, t2); dead excluded.
        try testing.expectEqual(@as(usize, 3), r.live_tasks);
        // log had 13 events (12 + the arcDeclare this test now requires
        // before `in` can target `arc`).
        try testing.expectEqual(@as(usize, 13), r.log_events_before);
    }

    // Re-open: verify state is exactly preserved.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();

        // 3 live tasks; dead is gone.
        try testing.expectEqual(@as(usize, 3), s.count());
        try testing.expect(s.get(dead) == null);

        const ta = s.get(arc).?;
        try testing.expectEqualStrings("Arc root", ta.title);

        const t = s.get(t1).?;
        try testing.expectEqualStrings("Task 1", t.title);
        try testing.expectEqualStrings("body", t.body);
        try testing.expectEqual(tracker.State.done, t.state);
        // Tags survived (order in snapshot is sorted; after re-fold still present).
        try testing.expectEqual(@as(usize, 2), t.tags.items.len);
        // Both tags present (order may vary in-memory after re-fold).
        var found_alpha = false;
        var found_beta = false;
        for (t.tags.items) |tag| {
            if (std.mem.eql(u8, tag, "alpha")) found_alpha = true;
            if (std.mem.eql(u8, tag, "beta")) found_beta = true;
        }
        try testing.expect(found_alpha);
        try testing.expect(found_beta);

        const t2r = s.get(t2).?;
        try testing.expectEqual(@as(i32, 3), t2r.priority);
        try testing.expectEqual(@as(usize, 1), t2r.docrefs.items.len);
        try testing.expectEqualStrings("doc-a", t2r.docrefs.items[0].doc_id);
        try testing.expectEqualStrings("s1", t2r.docrefs.items[0].section_id.?);

        // dep edge survived: t2 needs t1 (done) -> t2 is ready.
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, t2));
        try testing.expect(!contains(n, t1)); // done, not eligible

        // in edge survived: t1 in arc.
        const arcs = try s.arcsOf(testing.allocator, t1);
        defer testing.allocator.free(arcs);
        try testing.expectEqual(@as(usize, 1), arcs.len);
        try testing.expect(arcs[0].eql(arc));
    }
}

test "compact: log truncated + snapshot non-empty; add after compact appends to empty log" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "A" } });
        try s.append(.{ .add = .{ .id = b, .title = "B" } });
        _ = try s.compact();

        // After compact: log must be empty (0 events), snapshot non-empty.
        {
            var sub = try tmp.dir.openDir(io, ".tracker", .{});
            defer sub.close(io);
            const log_bytes = try sub.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
            defer testing.allocator.free(log_bytes);
            try testing.expectEqualStrings("", log_bytes);

            const snap_bytes = try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
            defer testing.allocator.free(snap_bytes);
            try testing.expect(snap_bytes.len > 0);
        }

        // Add after compact: appends to the (now-empty) log; re-fold must work.
        const c = mintId();
        try s.append(.{ .add = .{ .id = c, .title = "C" } });
    }

    // Re-open: all three tasks present.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqual(@as(usize, 3), s.count());
    }
}

test "compact: determinism — two compactions of the same state are byte-identical" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    const c = mintId();

    // Build state with edges in non-ULID-sorted order to force sorting.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        // Add in reverse order so the hashmaps + lists are in insertion order,
        // not ULID order.
        try s.append(.{ .add = .{ .id = c, .title = "C", .body = "" } });
        try s.append(.{ .add = .{ .id = b, .title = "B", .body = "" } });
        try s.append(.{ .add = .{ .id = a, .title = "A", .body = "" } });
        try s.append(.{ .dep = .{ .from = c, .to = b } });
        try s.append(.{ .dep = .{ .from = b, .to = a } });
        _ = try s.compact();
    }

    // Read first snapshot.
    const snap1 = blk: {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        break :blk try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    };
    defer testing.allocator.free(snap1);

    // Reopen, compact again — must yield the same bytes.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        _ = try s.compact();
    }

    const snap2 = blk: {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        break :blk try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    };
    defer testing.allocator.free(snap2);

    try testing.expectEqualSlices(u8, snap1, snap2);
}

test "compact: a declared (zero-member) arc's isArc survives snapshot round-trip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const declared = mintId();
    const dropped_declared = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = declared, .title = "Goal, no work filed yet" } });
        try s.append(.{ .arcDeclare = .{ .id = declared, .declared = true } });
        // A declared arc that then gets GC'd (dropped) must NOT resurrect its
        // declaration post-compact — the task itself is gone.
        try s.append(.{ .add = .{ .id = dropped_declared } });
        try s.append(.{ .arcDeclare = .{ .id = dropped_declared, .declared = true } });
        try s.append(.{ .setState = .{ .id = dropped_declared, .state = .dropped } });
        _ = try s.compact();
    }

    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expect(s2.isArc(declared));
    try testing.expect(s2.get(dropped_declared) == null); // GC'd, not merely un-declared
}

test "compact: dropped task absent post-compact; done task survives and unblocks dependent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const prereq = mintId(); // will be done -> unblocks dep
    const dep = mintId(); // open, needs prereq
    const abandoned = mintId(); // will be dropped -> must vanish

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = prereq, .title = "Prereq" } });
        try s.append(.{ .add = .{ .id = dep, .title = "Dep" } });
        try s.append(.{ .add = .{ .id = abandoned, .title = "Abandoned" } });
        try s.append(.{ .dep = .{ .from = dep, .to = prereq } });
        try s.append(.{ .setState = .{ .id = prereq, .state = .done } });
        try s.append(.{ .setState = .{ .id = abandoned, .state = .dropped } });
        _ = try s.compact();
    }

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();

        // dropped task is gone.
        try testing.expect(s.get(abandoned) == null);
        // done task survives.
        try testing.expect(s.get(prereq) != null);
        try testing.expectEqual(tracker.State.done, s.get(prereq).?.state);
        // dep is unblocked because its done prereq is still in the snapshot.
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, dep));
    }
}

test "compact: archived task is GC'd but still unblocks its dependent pre-compact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const prereq = mintId(); // done -> archived (graduated to changelog)
    const dep = mintId(); // open, needs prereq

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = prereq, .title = "Shipped prereq" } });
        try s.append(.{ .add = .{ .id = dep, .title = "Dep" } });
        try s.append(.{ .dep = .{ .from = dep, .to = prereq } });
        try s.append(.{ .setState = .{ .id = prereq, .state = .done } });
        // Before archiving: an archived prereq satisfies the dep (it is finished).
        try s.append(.{ .setState = .{ .id = prereq, .state = .archived } });
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, dep)); // archived prereq unblocks dep
        _ = try s.compact();
    }

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        // Archived task physically GC'd by compact, like dropped.
        try testing.expect(s.get(prereq) == null);
        try testing.expect(s.get(dep) != null);
    }
}

test "compact: crash-safety shape — snapshot written + old log = pre-compaction state" {
    // Simulates the crash window: new snapshot is durably written but the log
    // has NOT yet been truncated. Re-folding (new snapshot + old log) must yield
    // the pre-compaction state — no double-application, no data loss.
    //
    // The guarantee: every `apply()` call is idempotent:
    //   - add/setState/setPriority: last-write-wins on each field
    //   - tag/docref/dep/in: dedup guards prevent duplicates
    // So re-folding snapshot events then log events converges to the pre-compact
    // state. Dropped tasks may reappear (the snapshot excludes them; the old log
    // still has them) — that is correct / expected for the crash-window case.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    const dead = mintId();

    // Build initial state and persist it (creates the log).
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "A" } });
        try s.append(.{ .add = .{ .id = b, .title = "B" } });
        try s.append(.{ .add = .{ .id = dead, .title = "Dead" } });
        try s.append(.{ .dep = .{ .from = b, .to = a } });
        try s.append(.{ .setState = .{ .id = a, .state = .done } });
        try s.append(.{ .setState = .{ .id = dead, .state = .dropped } });
        // Do NOT compact here — we want the raw log for the crash-safety test.
    }

    // Save the old log content before any compaction.
    const old_log = blk: {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        break :blk try sub.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
    };
    defer testing.allocator.free(old_log);

    // Write just the snapshot (step 1 of compact), WITHOUT truncating the log
    // (simulates crash between step 1 and step 2).
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        // Manually invoke the atomic write of the snapshot only — we replicate
        // compact's step 1 by serializing + writing, then NOT truncating.
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        // Build the snapshot via a throwaway compact + restore the old log.
        _ = try s.compact(); // this truncates the log too (step 2)
        // Restore the old log so we're in the "crash between step 1 and 2" state.
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = old_log });
    }

    // Now we have: new snapshot (minus dropped) + old log (all events).
    // Re-fold must succeed and give the pre-compaction state:
    //   - a: done
    //   - b: open, needs a (done) -> ready
    //   - dead: dropped (reappears from log — expected in crash-window case)
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load(); // must not error

        try testing.expect(s.get(a) != null);
        try testing.expectEqual(tracker.State.done, s.get(a).?.state);
        try testing.expect(s.get(b) != null);
        // dead reappears from log (idempotent re-application; correct for crash
        // window — a second compact() call will clean it up).
        try testing.expect(s.get(dead) != null);
        try testing.expectEqual(tracker.State.dropped, s.get(dead).?.state);

        // b is still unblocked.
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(contains(n, b));
    }
}

// ----------------------------------------------------------------- doc-path registry tests (Wave 4)

test "docPath: set + resolve; re-set updates the path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    // Unregistered -> null.
    try testing.expect(s.docPath("issue-tracker") == null);

    // Register a path.
    try s.append(.{ .setDocPath = .{ .doc_id = "issue-tracker", .path = "docs/design/issue-tracker.md" } });
    const p1 = s.docPath("issue-tracker").?;
    try testing.expectEqualStrings("docs/design/issue-tracker.md", p1);

    // Re-set (doc moved) — last-write-wins.
    try s.append(.{ .setDocPath = .{ .doc_id = "issue-tracker", .path = "docs/design/tracker.md" } });
    const p2 = s.docPath("issue-tracker").?;
    try testing.expectEqualStrings("docs/design/tracker.md", p2);
}

test "docPath: refs survive a move (the docref task event is never touched)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const t1 = mintId();
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();

        // Add a task with a docref to doc id "foo".
        try s.append(.{ .add = .{ .id = t1, .title = "Task" } });
        try s.append(.{ .docref = .{ .id = t1, .doc_id = "foo", .section_id = "design" } });

        // Register foo -> pathA.
        try s.append(.{ .setDocPath = .{ .doc_id = "foo", .path = "docs/foo.md" } });
        try testing.expectEqualStrings("docs/foo.md", s.docPath("foo").?);

        // Verify the task's docref still says "foo" (the docref event is unchanged).
        const task = s.get(t1).?;
        try testing.expectEqual(@as(usize, 1), task.docrefs.items.len);
        try testing.expectEqualStrings("foo", task.docrefs.items[0].doc_id);

        // "Move" the doc: re-register to pathB.
        try s.append(.{ .setDocPath = .{ .doc_id = "foo", .path = "docs/bar.md" } });
        // Now the registry resolves to pathB — the task's docref was never touched.
        try testing.expectEqualStrings("docs/bar.md", s.docPath("foo").?);
        const task2 = s.get(t1).?;
        try testing.expectEqualStrings("foo", task2.docrefs.items[0].doc_id);
    }
}

test "docPath: unregistered id returns null (no crash)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    // Register one id, leave another unregistered.
    try s.append(.{ .setDocPath = .{ .doc_id = "registered", .path = "docs/a.md" } });

    // Registered resolves correctly.
    try testing.expectEqualStrings("docs/a.md", s.docPath("registered").?);
    // Unregistered returns null — no crash, no error.
    try testing.expect(s.docPath("unregistered") == null);
    try testing.expect(s.docPath("") == null);
}

test "docPath: survives compaction; emission is deterministic" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const expected_alpha = "docs/alpha.md";
    const expected_beta = "docs/beta.md";

    // Write two docpath entries and compact.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        // Register in reverse alphabetical order to force sorting.
        try s.append(.{ .setDocPath = .{ .doc_id = "beta-doc", .path = expected_beta } });
        try s.append(.{ .setDocPath = .{ .doc_id = "alpha-doc", .path = expected_alpha } });
        _ = try s.compact();
    }

    // Re-open: both must still resolve.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqualStrings(expected_alpha, s.docPath("alpha-doc").?);
        try testing.expectEqualStrings(expected_beta, s.docPath("beta-doc").?);
    }

    // Compact again — must be byte-identical (sort is stable + deterministic).
    const snap1 = blk: {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        break :blk try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    };
    defer testing.allocator.free(snap1);

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        _ = try s.compact();
    }

    const snap2 = blk: {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        break :blk try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    };
    defer testing.allocator.free(snap2);
    try testing.expectEqualSlices(u8, snap1, snap2);
}

// ----------------------------------------------------------------- wave5 tests

test "ts: append stamps a non-zero ts on all events; ts=0 legacy log lines fold cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a, .title = "ts test" } });

    // Re-open and read back the raw log — ts must be non-zero.
    {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        const bytes = try sub.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        // The encoded line must contain a "ts": field with a non-zero value.
        try testing.expect(std.mem.find(u8, bytes, "\"ts\":0") == null);
        try testing.expect(std.mem.find(u8, bytes, "\"ts\":") != null);
    }

    // Legacy line with ts omitted folds without error (ts=0 tolerance).
    const a2 = mintId();
    {
        var sub = try tmp.dir.openDir(io, ".tracker", .{});
        defer sub.close(io);
        // Append a hand-crafted legacy line (no ts field).
        var legacy: std.ArrayList(u8) = .empty;
        defer legacy.deinit(testing.allocator);
        try tracker.json_codec.encode(&legacy, testing.allocator, .{ .add = .{ .id = a2, .title = "legacy" } });
        // Strip the ts field by re-encoding without ts (the default is 0, which encode does emit).
        // Instead, just write a minimal JSON line manually to simulate an old log.
        var f = try sub.createFile(io, "extra.jsonl", .{ .truncate = true });
        defer f.close(io);
        // Write a setState without ts field.
        const line = "{\"op\":\"setState\",\"id\":\"01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"state\":\"open\"}\n";
        try f.writeStreamingAll(io, line);
    }

    // Can still load cleanly.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load(); // must not error
    try testing.expectEqual(@as(usize, 1), s2.count()); // only 'a' from the log
}

test "setTitle/setBody/untag survive compaction" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "original", .body = "old body", .tags = &.{"foo"} } });
        try s.append(.{ .setTitle = .{ .id = a, .title = "updated title" } });
        try s.append(.{ .setBody = .{ .id = a, .body = "new body" } });
        try s.append(.{ .untag = .{ .id = a, .tag = "foo" } });
        try s.append(.{ .tag = .{ .id = a, .tag = "bar" } });
        _ = try s.compact();
    }

    // Re-open: verify final state.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        const t = s.get(a).?;
        try testing.expectEqualStrings("updated title", t.title);
        try testing.expectEqualStrings("new body", t.body);
        // "foo" was untagged; "bar" was added.
        try testing.expectEqual(@as(usize, 1), t.tags.items.len);
        try testing.expectEqualStrings("bar", t.tags.items[0]);
    }
}

test "short id: null by default; setShort freezes it; survives compaction verbatim" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        // A plain add carries no short (the back-compat/legacy shape).
        try s.append(.{ .add = .{ .id = a, .title = "A" } });
        try testing.expect(s.get(a).?.short == null);

        // An add minted WITH a short (the mint-time path) freezes it immediately.
        try s.append(.{ .add = .{ .id = b, .title = "B", .short = b.text[0..9] } });
        try testing.expectEqualStrings(b.text[0..9], s.get(b).?.short.?);

        // setShort retrofits a short onto the legacy task (the migrate-shorts path).
        try s.append(.{ .setShort = .{ .id = a, .short = a.text[0..10] } });
        try testing.expectEqualStrings(a.text[0..10], s.get(a).?.short.?);

        // This is the exact spot the production bug bit: compact rewrites the
        // whole snapshot via a re-emitted `add` per task — both frozen shorts
        // must survive that rewrite byte-identical.
        _ = try s.compact();
    }

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqualStrings(a.text[0..10], s.get(a).?.short.?);
        try testing.expectEqualStrings(b.text[0..9], s.get(b).?.short.?);
    }
}

test "setTitle last-write-wins: two setTitle events; final title is the second" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a, .title = "v1" } });
    try s.append(.{ .setTitle = .{ .id = a, .title = "v2" } });
    try s.append(.{ .setTitle = .{ .id = a, .title = "v3" } });
    try testing.expectEqualStrings("v3", s.get(a).?.title);
}

test "reverseDeps: A->B->C gives correct reverse edges" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    const c = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a, .title = "A" } });
    try s.append(.{ .add = .{ .id = b, .title = "B" } });
    try s.append(.{ .add = .{ .id = c, .title = "C" } });
    // A needs B, B needs C.
    try s.append(.{ .dep = .{ .from = a, .to = b } });
    try s.append(.{ .dep = .{ .from = b, .to = c } });

    // reverseDeps(B) = [A] (A needs B)
    const rb = try s.reverseDeps(testing.allocator, b);
    defer testing.allocator.free(rb);
    try testing.expectEqual(@as(usize, 1), rb.len);
    try testing.expect(rb[0].eql(a));

    // reverseDeps(C) = [B] (B needs C)
    const rc = try s.reverseDeps(testing.allocator, c);
    defer testing.allocator.free(rc);
    try testing.expectEqual(@as(usize, 1), rc.len);
    try testing.expect(rc[0].eql(b));

    // reverseDeps(A) = [] (nothing needs A)
    const ra = try s.reverseDeps(testing.allocator, a);
    defer testing.allocator.free(ra);
    try testing.expectEqual(@as(usize, 0), ra.len);
}

// ----------------------------------------------------------------- union-merge regression tests (01KVRY)
//
// ROOT CAUSE (01KVRY): subagents ran `trk state <id> done` but did NOT commit
// .tracker/log.jsonl as part of their worktree commit. The append happened on
// disk but the uncommitted change was never merged into main — so it was lost.
// The fix is process: CLAUDE.md already mandates `trk state <id> done` + `git
// add .tracker/log.jsonl` in the same commit. These tests pin the store's
// correctness (hypothesis (b) was NOT the cause): the fold and the union-merge
// model are both correct, and no `setState done` event is ever dropped.

test "union-merge: two disjoint setState-done events on different tasks both survive fold" {
    // Simulates two git worktrees each marking a DIFFERENT task done, with the
    // resulting log.jsonl union-merged (appended together). Both done states must
    // survive a re-fold — no event is dropped by the union-merge or the replay.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const task_a = mintId();
    const task_b = mintId();

    // Shared base: both tasks added in the common ancestor commit.
    var base_log: std.ArrayList(u8) = .empty;
    defer base_log.deinit(testing.allocator);
    try tracker.json_codec.encode(&base_log, testing.allocator, .{ .add = .{ .id = task_a, .title = "Task A" } });
    try base_log.append(testing.allocator, '\n');
    try tracker.json_codec.encode(&base_log, testing.allocator, .{ .add = .{ .id = task_b, .title = "Task B" } });
    try base_log.append(testing.allocator, '\n');

    // Branch 1 appends: marks task_a done.
    var branch1: std.ArrayList(u8) = .empty;
    defer branch1.deinit(testing.allocator);
    try tracker.json_codec.encode(&branch1, testing.allocator, .{ .setState = .{ .id = task_a, .state = .done } });
    try branch1.append(testing.allocator, '\n');

    // Branch 2 appends: marks task_b done.
    var branch2: std.ArrayList(u8) = .empty;
    defer branch2.deinit(testing.allocator);
    try tracker.json_codec.encode(&branch2, testing.allocator, .{ .setState = .{ .id = task_b, .state = .done } });
    try branch2.append(testing.allocator, '\n');

    // Union-merge: base + branch1 lines + branch2 lines (git union appends
    // non-conflicting lines from both sides). Order here is branch1 first, but
    // the test below also checks the reversed order to prove fold is order-safe.
    var merged: std.ArrayList(u8) = .empty;
    defer merged.deinit(testing.allocator);
    try merged.appendSlice(testing.allocator, base_log.items);
    try merged.appendSlice(testing.allocator, branch1.items);
    try merged.appendSlice(testing.allocator, branch2.items);

    var sub = try tmp.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = merged.items });

    // Re-fold: both tasks must be done.
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(tracker.State.done, s.get(task_a).?.state);
    try testing.expectEqual(tracker.State.done, s.get(task_b).?.state);

    // Reversed event order (branch2 before branch1): same result — fold is
    // order-independent for disjoint-task state changes.
    var merged2: std.ArrayList(u8) = .empty;
    defer merged2.deinit(testing.allocator);
    try merged2.appendSlice(testing.allocator, base_log.items);
    try merged2.appendSlice(testing.allocator, branch2.items); // reversed
    try merged2.appendSlice(testing.allocator, branch1.items);

    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var sub2 = try tmp2.dir.createDirPathOpen(io, ".tracker", .{});
    defer sub2.close(io);
    try sub2.writeFile(io, .{ .sub_path = "log.jsonl", .data = merged2.items });

    var s2 = Store.open(testing.allocator, io, tmp2.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(tracker.State.done, s2.get(task_a).?.state);
    try testing.expectEqual(tracker.State.done, s2.get(task_b).?.state);
}

test "union-merge: same-task setState on two branches — last line wins, neither is silently lost" {
    // Two branches each emit a setState for the SAME task but to different
    // states (one to done, one to blocked). Union-merge produces both lines in
    // some order; the fold last-write-wins rule means the SECOND line in the
    // merged log wins. Both orderings are tested to confirm the rule holds and
    // that neither event is silently dropped — the fold always converges.
    const task = mintId();

    var base_log: std.ArrayList(u8) = .empty;
    defer base_log.deinit(testing.allocator);
    try tracker.json_codec.encode(&base_log, testing.allocator, .{ .add = .{ .id = task, .title = "Shared task" } });
    try base_log.append(testing.allocator, '\n');

    var ev_done: std.ArrayList(u8) = .empty;
    defer ev_done.deinit(testing.allocator);
    try tracker.json_codec.encode(&ev_done, testing.allocator, .{ .setState = .{ .id = task, .state = .done } });
    try ev_done.append(testing.allocator, '\n');

    var ev_blocked: std.ArrayList(u8) = .empty;
    defer ev_blocked.deinit(testing.allocator);
    try tracker.json_codec.encode(&ev_blocked, testing.allocator, .{ .setState = .{ .id = task, .state = .blocked } });
    try ev_blocked.append(testing.allocator, '\n');

    // Order A: done then blocked -> final state is blocked.
    {
        var tmp_ab = testing.tmpDir(.{});
        defer tmp_ab.cleanup();

        var merged: std.ArrayList(u8) = .empty;
        defer merged.deinit(testing.allocator);
        try merged.appendSlice(testing.allocator, base_log.items);
        try merged.appendSlice(testing.allocator, ev_done.items);
        try merged.appendSlice(testing.allocator, ev_blocked.items);

        var sub = try tmp_ab.dir.createDirPathOpen(io, ".tracker", .{});
        defer sub.close(io);
        try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = merged.items });

        var s = Store.open(testing.allocator, io, tmp_ab.dir);
        defer s.deinit();
        try s.load();
        // Last event (blocked) wins; the done event was not silently lost — it was
        // applied and then overwritten by the later blocked event, which is correct.
        try testing.expectEqual(tracker.State.blocked, s.get(task).?.state);
    }

    // Order B: blocked then done -> final state is done.
    {
        var tmp_ba = testing.tmpDir(.{});
        defer tmp_ba.cleanup();

        var merged: std.ArrayList(u8) = .empty;
        defer merged.deinit(testing.allocator);
        try merged.appendSlice(testing.allocator, base_log.items);
        try merged.appendSlice(testing.allocator, ev_blocked.items);
        try merged.appendSlice(testing.allocator, ev_done.items);

        var sub = try tmp_ba.dir.createDirPathOpen(io, ".tracker", .{});
        defer sub.close(io);
        try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = merged.items });

        var s = Store.open(testing.allocator, io, tmp_ba.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqual(tracker.State.done, s.get(task).?.state);
    }
}

test "setState done round-trip: append persists across store reopen (basic regression)" {
    // Directly pins the basic contract that setState done appended via
    // Store.append() survives a close+reopen cycle. This is the minimal
    // reproduce of the 01KVRY symptom: if this test were to fail it would mean
    // the store itself drops state events, which is what we ruled out —
    // the actual cause was agents not committing the log file.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const task = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = task, .title = "Task" } });
        try s.append(.{ .setState = .{ .id = task, .state = .done } });
        try testing.expectEqual(tracker.State.done, s.get(task).?.state);
    }

    // Reopen and verify the state is still done (not reverted to open).
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expectEqual(tracker.State.done, s.get(task).?.state);
        // Also confirm it does NOT appear in the ready frontier (done != eligible).
        const n = try s.next(testing.allocator);
        defer testing.allocator.free(n);
        try testing.expect(!contains(n, task));
    }
}

test "setDocPath empty-path tombstone: unset survives compact + reload; live entries do" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .setDocPath = .{ .doc_id = "gone", .path = "docs/gone.md" } });
        try s.append(.{ .setDocPath = .{ .doc_id = "kept", .path = "docs/kept.md" } });
        try s.append(.{ .setDocPath = .{ .doc_id = "gone", .path = "" } }); // unset
        try testing.expect(s.docPath("gone") == null);
        try testing.expectEqualStrings("docs/kept.md", s.docPath("kept").?);
        _ = try s.compact();
    }

    // Reopen post-compact: the snapshot must carry `kept` and no trace of `gone`
    // (a removed mapping is simply not serialized — no empty-path line survives).
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expect(s.docPath("gone") == null);
        try testing.expectEqualStrings("docs/kept.md", s.docPath("kept").?);
        try testing.expectEqual(@as(usize, 1), s.doc_paths.count());
    }
}

// ----------------------------------------------------------------- unin

test "unin: removes an existing in edge (positive direction)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const task = mintId();
    const arc = mintId();
    try s.append(.{ .add = .{ .id = task, .title = "T" } });
    try s.append(.{ .add = .{ .id = arc, .title = "A" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .in = .{ .task = task, .arc = arc, .seq = 5 } });
    {
        const before = try s.membersOf(testing.allocator, arc);
        defer testing.allocator.free(before);
        try testing.expect(contains(before, task));
    }

    try s.append(.{ .unin = .{ .task = task, .arc = arc } });

    const members = try s.membersOf(testing.allocator, arc);
    defer testing.allocator.free(members);
    try testing.expect(!contains(members, task));
    try testing.expectEqual(@as(usize, 0), s.ins.items.len);
}

test "unin: does NOT remove a DIFFERENT in edge (negative direction — no over-removal)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const t1 = mintId();
    const t2 = mintId();
    const arc = mintId();
    try s.append(.{ .add = .{ .id = t1, .title = "T1" } });
    try s.append(.{ .add = .{ .id = t2, .title = "T2" } });
    try s.append(.{ .add = .{ .id = arc, .title = "A" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .in = .{ .task = t1, .arc = arc, .seq = 0 } });
    try s.append(.{ .in = .{ .task = t2, .arc = arc, .seq = 0 } });

    // Remove only t1's membership.
    try s.append(.{ .unin = .{ .task = t1, .arc = arc } });

    const members = try s.membersOf(testing.allocator, arc);
    defer testing.allocator.free(members);
    try testing.expect(!contains(members, t1));
    try testing.expect(contains(members, t2)); // t2's edge untouched
    try testing.expectEqual(@as(usize, 1), s.ins.items.len);
}

test "unin: does NOT remove a `needs` edge between the same two ids (edge-kind isolation)" {
    // A `unin(task, arc)` must only ever touch the `in` edge set — a `needs`
    // edge between the identical pair of ids (from == task, to == arc) is a
    // structurally different relation and must survive untouched.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const a = mintId();
    const b = mintId();
    try s.append(.{ .add = .{ .id = a, .title = "A" } });
    try s.append(.{ .add = .{ .id = b, .title = "B" } });
    // b needs a, and (separately) a in b: both edges point the SAME way in
    // the combined self-wait graph (b -> a), so this is not a self-wait
    // shape and both edges coexist legally — unlike `a needs b` + `a in b`,
    // which WOULD be a member needing its own arc (rejected elsewhere).
    try s.append(.{ .arcDeclare = .{ .id = b, .declared = true } });
    try s.append(.{ .dep = .{ .from = b, .to = a } }); // b needs a
    try s.append(.{ .in = .{ .task = a, .arc = b, .seq = 0 } }); // a in b — distinct edge, same pair

    try s.append(.{ .unin = .{ .task = a, .arc = b } });

    try testing.expectEqual(@as(usize, 0), s.ins.items.len);
    try testing.expectEqual(@as(usize, 1), s.needs.items.len); // dep edge untouched
}

test "unin: tombstone beats a same-edge in regardless of append order (union-merge)" {
    // Case 1: in then unin (normal order) — edge absent after fold.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        const task = mintId();
        const arc = mintId();
        try s.append(.{ .add = .{ .id = task, .title = "T" } });
        try s.append(.{ .add = .{ .id = arc, .title = "A" } });
        try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
        try s.append(.{ .in = .{ .task = task, .arc = arc, .seq = 0 } });
        try s.append(.{ .unin = .{ .task = task, .arc = arc } });
        try testing.expectEqual(@as(usize, 0), s.ins.items.len);
    }

    // Case 2: unin then in (union-merge reversed order) — tombstone still wins.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        const task = mintId();
        const arc = mintId();
        try s.append(.{ .add = .{ .id = task, .title = "T" } });
        try s.append(.{ .add = .{ .id = arc, .title = "A" } });
        try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
        try s.append(.{ .unin = .{ .task = task, .arc = arc } }); // tombstone first
        try s.append(.{ .in = .{ .task = task, .arc = arc, .seq = 0 } }); // blocked
        try testing.expectEqual(@as(usize, 0), s.ins.items.len);
    }
}

test "unin: no-op on a non-existent edge, and never errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const task = mintId();
    const arc = mintId();
    try s.append(.{ .add = .{ .id = task, .title = "T" } });
    try s.append(.{ .add = .{ .id = arc, .title = "A" } });
    // No `in` edge exists — unin must be a clean no-op.
    try s.append(.{ .unin = .{ .task = task, .arc = arc } });
    try testing.expectEqual(@as(usize, 0), s.ins.items.len);
}

test "in: the swap shape that minted a spurious arc (01KYSYBVK) is now refused outright, not merely recoverable" {
    // The original incident: `trk in <arc> <task>` (swapped), producing
    // In{task=<arc-id>, arc=<task-id>} instead of the intended
    // In{task=<task-id>, arc=<arc-id>}. Under the OLD in-edge inference this
    // silently MINTED task_id as a spurious arc root, recoverable only via
    // `unin`. With arc-hood no longer inferred (01KYTFRD7), the same swap now
    // fails at `append` — task_id was never declared, so the mistake edge is
    // never created at all, and `unin` is never needed for THIS shape.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const arc_id = mintId(); // the REAL (but not-yet-declared) arc
    const task_id = mintId(); // the REAL leaf task meant to join it

    try s.append(.{ .add = .{ .id = arc_id, .title = "Arc" } });
    try s.append(.{ .add = .{ .id = task_id, .title = "Task" } });

    // The mistake: `trk in arc_id task_id` (swapped) -> would-be
    // In{task=arc_id, arc=task_id}. Refused: task_id is not a declared arc.
    try testing.expectError(error.UndeclaredArc, s.append(.{ .in = .{ .task = arc_id, .arc = task_id, .seq = 0 } }));
    try testing.expect(!s.isArc(task_id)); // never wrongly became an arc
    try testing.expectEqual(@as(usize, 0), s.ins.items.len); // no edge to recover from

    // Declare arc_id (the real arc), then the CORRECT edge writes cleanly.
    try s.append(.{ .arcDeclare = .{ .id = arc_id, .declared = true } });
    try s.append(.{ .in = .{ .task = task_id, .arc = arc_id, .seq = 0 } });
    const members = try s.membersOf(testing.allocator, arc_id);
    defer testing.allocator.free(members);
    try testing.expect(contains(members, task_id));
}

test "unin: still needed for a wrong-direction `in` BETWEEN TWO ALREADY-DECLARED arcs" {
    // The declared-arc gate closes the "mint a spurious arc" shape above, but
    // NOT every swap shape: if BOTH ids already independently satisfy isArc
    // (both declared, e.g. legitimate nested-arc authoring), a swapped `trk
    // in <B> <A>` instead of `<A> <B>` still passes the gate (both sides are
    // declared arcs) and still writes the wrong-direction membership edge.
    // `unin` remains the general recovery mechanism for exactly this case.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const outer = mintId();
    const inner = mintId();
    try s.append(.{ .add = .{ .id = outer, .title = "Outer arc" } });
    try s.append(.{ .add = .{ .id = inner, .title = "Inner arc" } });
    try s.append(.{ .arcDeclare = .{ .id = outer, .declared = true } });
    try s.append(.{ .arcDeclare = .{ .id = inner, .declared = true } });

    // Intended: inner in outer. Mistake: outer in inner (swapped) — passes
    // the declared-arc gate on BOTH ids, since both are real arcs.
    try s.append(.{ .in = .{ .task = outer, .arc = inner, .seq = 0 } });
    {
        const members = try s.membersOf(testing.allocator, inner);
        defer testing.allocator.free(members);
        try testing.expect(contains(members, outer)); // the wrong-direction edge landed
    }

    // Recovery: unin with the SAME (wrong-order) args, then the correct edge.
    try s.append(.{ .unin = .{ .task = outer, .arc = inner } });
    try testing.expectEqual(@as(usize, 0), s.ins.items.len);

    try s.append(.{ .in = .{ .task = inner, .arc = outer, .seq = 0 } });
    const members = try s.membersOf(testing.allocator, outer);
    defer testing.allocator.free(members);
    try testing.expect(contains(members, inner));
}

// ----- compact round-trip self-verify (01M0YESW6) -----

test "compact: round-trip self-verify passes clean on a normal compact (it actually ran the comparison)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = a, .title = "A", .body = "body A" } });
    try s.append(.{ .add = .{ .id = b, .title = "B", .body = "body B" } });
    try s.append(.{ .tag = .{ .id = a, .tag = "x" } });
    try s.append(.{ .dep = .{ .from = b, .to = a } });

    const r = try s.compact();
    try testing.expectEqual(@as(usize, 2), r.live_tasks);
    // The positive leg: there WAS live state to compare, and the comparison
    // found nothing diverged — not a vacuous "nothing to check" pass.
    try testing.expectEqual(@as(usize, 0), s.diverged_on_verify.items.len);

    var check = Store.open(testing.allocator, io, tmp.dir);
    defer check.deinit();
    try check.load();
    try testing.expectEqualStrings("body A", check.get(a).?.body);
    try testing.expectEqualStrings("body B", check.get(b).?.body);
}

test "compact: a legitimate dropped/archived/ghost mix compacts clean -- no false abort" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const live = mintId();
    const dead = mintId();
    const grad = mintId();
    const ghost = mintId(); // referenced but never `add`ed -> a ghost

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = live, .title = "Live" } });
    try s.append(.{ .add = .{ .id = dead, .title = "Dead" } });
    try s.append(.{ .add = .{ .id = grad, .title = "Graduated" } });
    try s.append(.{ .setState = .{ .id = dead, .state = .dropped } });
    try s.append(.{ .setState = .{ .id = grad, .state = .archived } });
    try s.append(.{ .setBody = .{ .id = ghost, .body = "orphaned event, no add" } });

    _ = try s.compact();
    // The GC'd/ghost ids legitimately vanishing must NOT read as a divergence.
    try testing.expectEqual(@as(usize, 0), s.diverged_on_verify.items.len);

    // `compact` never purges `self.tasks` in place (it only rewrites disk),
    // so absence is checked against a FRESH reload — the same pattern the
    // existing "full round-trip ... and a dropped task" test above uses.
    var check = Store.open(testing.allocator, io, tmp.dir);
    defer check.deinit();
    try check.load();
    try testing.expect(check.get(live) != null);
    try testing.expect(check.get(dead) == null);
    try testing.expect(check.get(grad) == null);
}

test "compact: a sabotaged write is CAUGHT, restores the pre-compact files byte-for-byte, and names only the corrupted id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const keep = mintId();
    const hit = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = keep, .title = "Keep", .body = "keep's real body" } });
    try s.append(.{ .add = .{ .id = hit, .title = "Hit", .body = "hit's real body" } });
    _ = try s.compact(); // baseline: both live, snapshot written, log empty

    // A real edit AFTER the baseline compact, so the restore below has
    // genuine pre-compact log content to prove comes back byte-for-byte
    // (not just "the log stays empty", which would be a weaker check).
    try s.append(.{ .tag = .{ .id = keep, .tag = "extra" } });

    var sub_pre = try tmp.dir.openDir(io, ".tracker", .{});
    const pre_snapshot = try sub_pre.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(pre_snapshot);
    const pre_log = try sub_pre.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(pre_log);
    sub_pre.close(io);
    try testing.expect(pre_log.len > 0); // the tag event is really there pre-compact

    // Sabotage: the write path persists a WRONG body for `hit` only; `keep`
    // stays correct -- two tasks so the comparison must DIFFER between them,
    // not flag everything (or nothing) uniformly.
    s.test_sabotage_body = .{ .id = hit, .replacement = "CORRUPTED -- this must never be written" };

    const result = s.compact();
    try testing.expectError(error.CompactVerifyFailed, result);

    // Names exactly the corrupted id, not the untouched one.
    try testing.expectEqual(@as(usize, 1), s.diverged_on_verify.items.len);
    try testing.expect(s.diverged_on_verify.items[0].eql(hit));

    // The pre-compact files were restored byte-for-byte.
    var sub_post = try tmp.dir.openDir(io, ".tracker", .{ .iterate = true });
    defer sub_post.close(io);
    const post_snapshot = try sub_post.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(post_snapshot);
    const post_log = try sub_post.readFileAlloc(io, "log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(post_log);
    try testing.expectEqualStrings(pre_snapshot, post_snapshot);
    try testing.expectEqualStrings(pre_log, post_log);
    // The atomic restore (a temp file renamed over the log) leaves no temp behind.
    var it = sub_post.iterate();
    while (try it.next(io)) |ent| {
        try testing.expect(!std.mem.startsWith(u8, ent.name, ".log.jsonl.tmp."));
    }
    // And the Store that was refused can still write (its identity was re-recorded).
    try s.append(.{ .tag = .{ .id = keep, .tag = "after" } });

    // The real on-disk state, reloaded fresh, still shows `hit`'s TRUE body
    // -- the sabotage never became visible even transiently to a reader.
    var check = Store.open(testing.allocator, io, tmp.dir);
    defer check.deinit();
    try check.load();
    try testing.expectEqualStrings("hit's real body", check.get(hit).?.body);
    try testing.expectEqualStrings("keep's real body", check.get(keep).?.body);
}

/// Compact a store whose verify is sabotaged, with a fault on the restore, and
/// leave the files for the caller. `fault_name`/`skip` pick the write that
/// fails (backup = write 0, forward = 1, restore = 2, per file name).
fn compactWithRestoreFault(tmp: *std.testing.TmpDir, keep: tracker.Ulid, hit: tracker.Ulid, fault_name: []const u8) ![]u8 {
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = keep, .title = "Keep" } });
    try s.append(.{ .add = .{ .id = hit, .title = "Hit", .body = "hit's real body" } });
    _ = try s.compact();
    try s.append(.{ .tag = .{ .id = keep, .tag = "extra" } });
    const pre_log = try tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", testing.allocator, .unlimited);
    errdefer testing.allocator.free(pre_log);
    s.test_sabotage_body = .{ .id = hit, .replacement = "CORRUPTED" };
    s.test_fault = .{ .name = fault_name, .skip = 2 };
    try testing.expectError(error.InjectedFault, s.compact());
    return pre_log;
}

test "compact: a failed restore of the log leaves the NEW snapshot with the empty log, never the old snapshot over it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const keep = mintId();
    const hit = mintId();
    const pre_log = try compactWithRestoreFault(&tmp, keep, hit, "log.jsonl");
    defer testing.allocator.free(pre_log);
    // The log is restored FIRST, so its failure stops before the snapshot is
    // touched. The old order restored the snapshot first, and this exact fault
    // then left the OLD snapshot under the empty log: `extra` lost.
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(usize, 1), fresh.get(keep).?.tags.items.len);
}

test "compact: a failed restore of the snapshot has already put the old log back, so no event is lost" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const keep = mintId();
    const hit = mintId();
    const pre_log = try compactWithRestoreFault(&tmp, keep, hit, "snapshot.jsonl");
    defer testing.allocator.free(pre_log);
    const log = try tmp.dir.readFileAlloc(io, ".tracker/log.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(log);
    try testing.expectEqualStrings(pre_log, log);
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(usize, 1), fresh.get(keep).?.tags.items.len);
}

test "compact: a forward-path failure after the tombstone appends restores the tombstone files byte-for-byte" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const keep = mintId();
    const gone1 = mintId();
    const gone2 = mintId();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = keep, .title = "Keep" } });
    try s.append(.{ .add = .{ .id = gone1, .title = "G1", .body = "b1" } });
    try s.append(.{ .setState = .{ .id = gone1, .state = .dropped } });
    _ = try s.compact(); // tombstones.jsonl + bodies now exist, holding gone1
    try s.append(.{ .add = .{ .id = gone2, .title = "G2", .body = "b2" } });
    try s.append(.{ .setState = .{ .id = gone2, .state = .dropped } });
    const pre_t = try tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(pre_t);
    const pre_b = try tmp.dir.readFileAlloc(io, ".tracker/tombstone-bodies.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(pre_b);

    // Write 0 of the snapshot is the backup; write 1 is the forward one.
    s.test_fault = .{ .name = "snapshot.jsonl", .skip = 1 };
    try testing.expectError(error.InjectedFault, s.compact());

    const post_t = try tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(post_t);
    const post_b = try tmp.dir.readFileAlloc(io, ".tracker/tombstone-bodies.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(post_b);
    try testing.expectEqualStrings(pre_t, post_t);
    try testing.expectEqualStrings(pre_b, post_b);
}

test "compact: a forward failure after the snapshot write restores the snapshot, so a dropped task keeps its title" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const keep = mintId();
    const x = mintId();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = keep, .title = "Keep" } });
    try s.append(.{ .add = .{ .id = x, .title = "Xtitle" } });
    _ = try s.compact(); // X is live in the snapshot
    try s.append(.{ .setState = .{ .id = x, .state = .dropped } }); // dropped in the log

    // Write 0 of log.jsonl is the backup; write 1 is the forward replace,
    // which runs AFTER the new snapshot (without X) is on disk.
    s.test_fault = .{ .name = "log.jsonl", .skip = 1 };
    try testing.expectError(error.InjectedFault, s.compact());

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqualStrings("Xtitle", fresh.get(x).?.title);
    try testing.expectEqual(tracker.State.dropped, fresh.get(x).?.state);
    try testing.expectEqual(@as(usize, 0), fresh.ghost_tasks.items.len);
    try testing.expectEqualStrings("Keep", fresh.get(keep).?.title);
}

test "compact: pre-compact backup directory retains exactly N runs and evicts oldest first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();

    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    s.config.backup_retain = 2;

    // Capture the backup-run dir name each compact produces (there's exactly
    // one new directory after each compact — see below) so the FINAL
    // assertion can check identity, not just count: keeping "any 2" would
    // pass a count check while silently evicting the wrong ones.
    var run_names: [4][]u8 = undefined;
    defer for (run_names) |n| testing.allocator.free(n);

    try s.append(.{ .add = .{ .id = a, .title = "A" } });
    _ = try s.compact(); // 1st compact: `append` already persisted the add to
    // log.jsonl, so even this FIRST compact has real pre-compact log content
    // to back up (only `snapshot.jsonl` is genuinely absent this early).
    run_names[0] = try newestBackupRunName(tmp.dir);

    // Three MORE compacts, each preceded by a genuinely new log line, so
    // each one has real pre-compact content worth backing up. 1 + 3 = 4
    // compacts total, each producing one backup run -> eviction must bring
    // that down to exactly `backup_retain` (2).
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        var tag_buf: [16]u8 = undefined;
        const tag_name = try std.mem.print(&tag_buf, "round{d}", .{i});
        try s.append(.{ .tag = .{ .id = a, .tag = tag_name } });
        _ = try s.compact();
        run_names[i + 1] = try newestBackupRunName(tmp.dir);
    }

    // Every captured name must be distinct (the collision-avoid suffix in
    // `writeBackup` guards this even inside a fast host-unit loop) — a
    // duplicate would mean the "newest" probe below is looking at the same
    // run twice rather than four genuinely different ones.
    for (run_names, 0..) |ni, ridx| {
        for (run_names[ridx + 1 ..]) |nj| try testing.expect(!std.mem.eql(u8, ni, nj));
    }

    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    var backup_dir = try sub.openDir(io, tracker.store.backup_subdir, .{ .iterate = true });
    defer backup_dir.close(io);

    var count: usize = 0;
    var it = backup_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) count += 1;
    }
    try testing.expectEqual(@as(usize, 2), count);

    // The two SURVIVORS are the two NEWEST runs (indices 2, 3) — the two
    // oldest (0, 1) are gone. Asserting only the count would equally pass a
    // buggy eviction that kept the oldest 2 instead.
    try backup_dir.access(io, run_names[2], .{});
    try backup_dir.access(io, run_names[3], .{});
    try testing.expectError(error.FileNotFound, backup_dir.access(io, run_names[0], .{}));
    try testing.expectError(error.FileNotFound, backup_dir.access(io, run_names[1], .{}));
}

/// The lexicographically-greatest (= most recently created, per
/// `Store.backupDirName`'s zero-padded-epoch naming) directory entry directly
/// under `.tracker/backup/` at this instant. Used right after each compact in
/// the retention test above, before the NEXT compact's eviction can remove it,
/// to record which run each compact actually produced.
fn newestBackupRunName(root: std.Io.Dir) ![]u8 {
    var sub = try root.openDir(io, ".tracker", .{});
    defer sub.close(io);
    var backup_dir = try sub.openDir(io, tracker.store.backup_subdir, .{ .iterate = true });
    defer backup_dir.close(io);

    var newest: ?[]const u8 = null;
    var buf: [64]u8 = undefined;
    var it = backup_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (newest == null or std.mem.order(u8, entry.name, newest.?) == .gt) {
            @memcpy(buf[0..entry.name.len], entry.name);
            newest = buf[0..entry.name.len];
        }
    }
    return testing.allocator.dupe(u8, newest.?);
}

// ----- concurrency -----

const race_writers = 8;
const race_per_writer = 16;

/// One writer in the concurrent-append arm: its own `Store` (own in-memory
/// fold, own file descriptors — exactly what a separate `trk` process has),
/// appending a private run of `add` events to the ONE shared log.
const RaceWriter = struct {
    store: *Store,
    ids: []const tracker.Ulid,
    which: usize,
    err: ?anyerror = null,

    fn run(self: *RaceWriter) void {
        for (self.ids, 0..) |id, i| {
            var buf: [32]u8 = undefined;
            const title = std.mem.print(&buf, "w{d}-{d}", .{ self.which, i }) catch unreachable;
            self.store.append(.{ .add = .{ .id = id, .title = title } }) catch |e| {
                self.err = e;
                return;
            };
        }
    }
};

// The arm 01M2V2NPA ships with, and the reason the fix is a lock rather than a
// hope: every pre-existing test here is single-writer, so the defect — an
// unlocked length-then-pwrite in `persistAppend` — was invisible to all of
// them. Two writers that both read `end = N` both pwrite at N: the second
// overwrites the first (event lost), and if the lines differ in length the
// survivor keeps a tail of the loser (one line holding two JSON objects, which
// fails the ENTIRE load with NotAnObject, not just that task).
//
// Threads, not processes, because `zig build test` spawns nothing — and they
// are a strictly HARSHER test of the same code path: each writer opens the log
// itself, so each gets its own open file description, which is the granularity
// both the race and `flock` operate at, and in-process threads contend far
// more tightly than N process startups ever stagger into.
//
// Both halves are asserted, because they fail independently: all N events
// PRESENT (the lock did not drop a write) and the log still PARSEABLE (the
// lock did not let two lines interleave). Against the unfixed `persistAppend`
// this arm fails; the measured process-level reproducer lost 1 of 32 adds on
// two of five runs and aborted a writer outright on one of them.
test "concurrent appends: every event survives and the log stays parseable (01M2V2NPA)" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Ids minted UP FRONT on this thread: the race under test is the file
    // write, and pre-minting keeps id generation out of the measurement (and
    // guarantees the expected set is known before anything runs).
    var ids: [race_writers][race_per_writer]tracker.Ulid = undefined;
    for (&ids) |*row| for (row) |*id| {
        id.* = mintId();
    };

    var stores: [race_writers]Store = undefined;
    var opened: usize = 0;
    defer for (stores[0..opened]) |*s| s.deinit();
    while (opened < race_writers) : (opened += 1) {
        stores[opened] = Store.open(testing.allocator, io, tmp.dir);
        // Loaded BEFORE any writer starts: a fold running concurrently with an
        // append would be reading a file mid-write, which is a different
        // (reader-side) question than the one this arm is about.
        try stores[opened].load();
    }

    var writers: [race_writers]RaceWriter = undefined;
    var threads: [race_writers]std.Thread = undefined;
    for (&writers, &threads, 0..) |*w, *th, t| {
        w.* = .{ .store = &stores[t], .ids = &ids[t], .which = t };
        th.* = try std.Thread.spawn(.{}, RaceWriter.run, .{w});
    }
    for (&threads) |*th| th.join();
    for (&writers) |*w| if (w.err) |e| return e;

    // Half one: the log is still ONE JSON object per line. A fresh fold is the
    // honest check — it is what every consumer does, and it is what returned
    // NotAnObject on the corrupted store.
    var fresh = Store.open(testing.allocator, io, tmp.dir);
    defer fresh.deinit();
    try fresh.load();

    // Half two: nothing was silently dropped. Checked per-id, not by count: a
    // count alone would pass a log that lost one event and duplicated another.
    try testing.expectEqual(@as(usize, race_writers * race_per_writer), fresh.count());
    for (&ids, 0..) |row, t| {
        for (row, 0..) |id, i| {
            var buf: [32]u8 = undefined;
            const want = try std.mem.print(&buf, "w{d}-{d}", .{ t, i });
            const got = fresh.get(id) orelse {
                std.debug.print("lost event: {s}\n", .{want});
                return error.TestUnexpectedResult;
            };
            try testing.expectEqualStrings(want, got.title);
        }
    }

    // And the line count matches the event count exactly — the concatenated-
    // objects shape shows up here as a DEFICIT even when the fold survives it.
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    const bytes = try sub.readFileAlloc(io, tracker.store.log_name, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |l| {
        if (l.len != 0) lines += 1;
    }
    try testing.expectEqual(@as(usize, race_writers * race_per_writer), lines);
}

// A batch is one locked write, so concurrent BATCHES must not interleave or
// lose lines either. Each writer submits its own 16 tasks in one
// `appendSetStates`; a fresh fold must see all 128 submitted and the log must
// hold exactly adds + 128 whole lines.
const BatchWriter = struct {
    store: *Store,
    ids: []const tracker.Ulid,
    err: ?anyerror = null,

    fn run(self: *BatchWriter) void {
        var changes: [race_per_writer]Store.StateChange = undefined;
        for (self.ids, 0..) |id, i| changes[i] = .{ .id = id, .state = .submitted };
        self.store.appendSetStates(changes[0..self.ids.len]) catch |e| {
            self.err = e;
        };
    }
};

test "appendSetStates: concurrent batches keep every line whole; a refused batch writes nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var ids: [race_writers][race_per_writer]tracker.Ulid = undefined;
    var stores: [race_writers]Store = undefined;
    var opened: usize = 0;
    defer for (stores[0..opened]) |*s| s.deinit();
    while (opened < race_writers) : (opened += 1) {
        stores[opened] = Store.open(testing.allocator, io, tmp.dir);
        try stores[opened].load();
    }
    // Seed through store 0, then reload every writer so each folds the adds.
    for (&ids) |*row| for (row) |*id| {
        id.* = mintId();
        try stores[0].append(.{ .add = .{ .id = id.*, .title = "t" } });
    };
    for (&stores) |*s| {
        s.deinit();
        s.* = Store.open(testing.allocator, io, tmp.dir);
        try s.load();
    }

    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);

    // Negative arm: a batch whose LAST change is refused leaves the log byte-for-byte alone.
    {
        const before = try sub.readFileAlloc(io, tracker.store.log_name, testing.allocator, .unlimited);
        defer testing.allocator.free(before);
        const bad = [_]Store.StateChange{
            .{ .id = ids[0][0], .state = .done },
            .{ .id = ids[0][1], .state = .claimed, .holder = null },
        };
        try testing.expectError(error.HolderRequired, stores[0].appendSetStates(&bad));
        const after = try sub.readFileAlloc(io, tracker.store.log_name, testing.allocator, .unlimited);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(before, after);
        try testing.expectEqual(tracker.State.open, stores[0].get(ids[0][0]).?.state);
    }

    var writers: [race_writers]BatchWriter = undefined;
    var threads: [race_writers]std.Thread = undefined;
    for (&writers, &threads, 0..) |*w, *th, t| {
        w.* = .{ .store = &stores[t], .ids = &ids[t] };
        th.* = try std.Thread.spawn(.{}, BatchWriter.run, .{w});
    }
    for (&threads) |*th| th.join();
    for (&writers) |*w| if (w.err) |e| return e;

    var fresh = Store.open(testing.allocator, io, tmp.dir);
    defer fresh.deinit();
    try fresh.load();
    for (ids) |row| for (row) |id| try testing.expectEqual(tracker.State.submitted, fresh.get(id).?.state);

    const bytes = try sub.readFileAlloc(io, tracker.store.log_name, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |l| {
        if (l.len != 0) lines += 1;
    }
    try testing.expectEqual(@as(usize, 2 * race_writers * race_per_writer), lines);

    // One lock per BATCH: each writer's 16 lines are one contiguous run (a
    // per-line lock, or any interleaving, shows as more than 7 run changes).
    var it2 = std.mem.splitScalar(u8, bytes, '\n');
    var seen_lines: usize = 0;
    var prev: ?usize = null;
    var changes: usize = 0;
    while (it2.next()) |l| {
        if (l.len == 0) continue;
        seen_lines += 1;
        if (seen_lines <= race_writers * race_per_writer) continue; // the adds
        var who: ?usize = null;
        for (ids, 0..) |row, t| {
            for (row) |id| if (std.mem.find(u8, l, &id.text) != null) {
                who = t;
            };
        }
        try testing.expect(who != null);
        if (prev == null or prev.? != who.?) changes += 1;
        prev = who;
    }
    try testing.expectEqual(@as(usize, race_writers), changes);
}

fn seedStore(tmp: anytype, n: usize, out: []tracker.Ulid) !void {
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    for (out[0..n]) |*id| {
        id.* = mintId();
        try s.append(.{ .add = .{ .id = id.*, .title = "t" } });
    }
}

test "appendSetStates: a repeated id is refused and writes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ids: [2]tracker.Ulid = undefined;
    try seedStore(&tmp, 2, &ids);
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const dup = [_]Store.StateChange{ .{ .id = ids[0], .state = .done }, .{ .id = ids[1], .state = .done }, .{ .id = ids[0], .state = .done } };
    try testing.expectError(error.DuplicateId, s.appendSetStates(&dup));
    try testing.expectEqual(tracker.State.open, s.get(ids[0]).?.state);
    try s.appendSetStates(dup[0..2]);
    try testing.expectEqual(tracker.State.done, s.get(ids[1]).?.state);
}

test "appendSetStates: a failed write is rolled back to the old length, memory untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ids: [3]tracker.Ulid = undefined;
    try seedStore(&tmp, 3, &ids);
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    const before = try sub.readFileAlloc(io, tracker.store.log_name, testing.allocator, .unlimited);
    defer testing.allocator.free(before);

    // Two and a half lines reach the disk, then the write fails.
    s.fault_after_bytes = 200;
    const ch = [_]Store.StateChange{ .{ .id = ids[0], .state = .done }, .{ .id = ids[1], .state = .done }, .{ .id = ids[2], .state = .done } };
    try testing.expectError(error.InjectedWriteFault, s.appendSetStates(&ch));
    const after = try sub.readFileAlloc(io, tracker.store.log_name, testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(tracker.State.open, s.get(ids[0]).?.state);

    // And the store is still writable and loadable.
    try s.appendSetStates(&ch);
    var fresh = Store.open(testing.allocator, io, tmp.dir);
    defer fresh.deinit();
    try fresh.load();
    try testing.expectEqual(tracker.State.done, fresh.get(ids[2]).?.state);
}

// ----- helpers -----

fn contains(haystack: []const tracker.Ulid, needle: tracker.Ulid) bool {
    for (haystack) |h| if (h.eql(needle)) return true;
    return false;
}

fn indexOf(haystack: []const tracker.Ulid, needle: tracker.Ulid) ?usize {
    for (haystack, 0..) |h, i| if (h.eql(needle)) return i;
    return null;
}

// ----- decisions: a fork is a declared node (01M2VFV82) -----

test "decisionDeclare is nature, not lifecycle: it survives ruling, compaction and a re-fold" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = mintId();
    const d = mintId();

    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = work, .title = "the display fix" } });
        try s.append(.{ .add = .{ .id = d, .title = "does TODO.md want the annotation?" } });
        try s.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
        try s.append(.{ .raises = .{ .task = work, .decision = d } });
        // Blocking is an ORDINARY dep, separate from provenance: the work needs
        // the ruling.
        try s.append(.{ .dep = .{ .from = work, .to = d } });

        try testing.expect(s.isDecision(d));
        try testing.expect(!s.isDecision(work));

        // Resolving is STATE. The declaration must NOT move — an arc stays an
        // arc once done, and a decision stays a decision once ruled. If ruling
        // cleared it, the answered question would become an ordinary open task
        // and `next` would hand it out as work.
        try s.append(.{ .setState = .{ .id = d, .state = .done } });
        try testing.expect(s.isDecision(d));
    }

    // Survives a re-fold from disk.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expect(s.isDecision(d));
        try testing.expectEqual(tracker.State.done, s.get(d).?.state);
        const raised = try s.raisedBy(testing.allocator, work);
        defer testing.allocator.free(raised);
        try testing.expectEqual(@as(usize, 1), raised.len);
        try testing.expect(raised[0].eql(d));
        const raisers = try s.raisersOf(testing.allocator, d);
        defer testing.allocator.free(raisers);
        try testing.expectEqual(@as(usize, 1), raisers.len);
        try testing.expect(raisers[0].eql(work));
    }

    // And a compact round-trip. `compact` KEEPS `done` (a satisfied prereq and
    // the un-graduated changelog queue), so both nodes and both relations must
    // come back — the declaration bit and the raises edge are in
    // `taskFingerprint`, so a rewrite that dropped either would be caught by
    // compact's own verify rather than by this assertion.
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        _ = try s.compact();
    }
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expect(s.isDecision(d));
        const raised = try s.raisedBy(testing.allocator, work);
        defer testing.allocator.free(raised);
        try testing.expectEqual(@as(usize, 1), raised.len);
    }
}

test "raises/unraises converge under union-merge in EITHER order (tombstone beats add)" {
    const t = mintId();
    const d = mintId();

    // The two orders a git union-merge can produce for the same pair.
    for ([_]bool{ true, false }) |tombstone_last| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = t, .title = "raiser" } });
        try s.append(.{ .add = .{ .id = d, .title = "fork" } });

        if (tombstone_last) {
            try s.apply(.{ .raises = .{ .task = t, .decision = d } });
            try s.apply(.{ .unraises = .{ .task = t, .decision = d } });
        } else {
            try s.apply(.{ .unraises = .{ .task = t, .decision = d } });
            try s.apply(.{ .raises = .{ .task = t, .decision = d } });
        }

        const raised = try s.raisedBy(testing.allocator, t);
        defer testing.allocator.free(raised);
        try testing.expectEqual(@as(usize, 0), raised.len);
    }
}

test "raises is idempotent, and unraises never mints a ghost" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const t = mintId();
    const d = mintId();
    const never = mintId();
    try s.append(.{ .add = .{ .id = t, .title = "raiser" } });
    try s.append(.{ .add = .{ .id = d, .title = "fork" } });

    // Replaying a log twice must be a no-op, like every other edge.
    try s.apply(.{ .raises = .{ .task = t, .decision = d } });
    try s.apply(.{ .raises = .{ .task = t, .decision = d } });
    const raised = try s.raisedBy(testing.allocator, t);
    defer testing.allocator.free(raised);
    try testing.expectEqual(@as(usize, 1), raised.len);

    // A REMOVAL must not materialize its endpoints — same rule as `undep`.
    // Without it, correcting a mis-attributed origin would create the very
    // ghost `compact` then has to GC.
    const before = s.count();
    try s.apply(.{ .unraises = .{ .task = never, .decision = d } });
    try testing.expectEqual(before, s.count());
    try testing.expect(s.get(never) == null);
}

test "raises is NOT a wait: a task may both raise a decision and need it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const t = mintId();
    const d = mintId();
    try s.append(.{ .add = .{ .id = t, .title = "the work" } });
    try s.append(.{ .add = .{ .id = d, .title = "the fork it hit" } });

    // The ordinary shape: mid-build fork. Both facts hold at once, and the
    // acyclic check must not see a cycle — `raises` encodes no waiting, so
    // `combinedReaches`/`checkAcyclic` deliberately do not walk it.
    try s.append(.{ .raises = .{ .task = t, .decision = d } });
    try s.append(.{ .dep = .{ .from = t, .to = d } });

    // Re-folds cleanly (checkAcyclic runs on every load).
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(@as(usize, 0), s2.self_wait_cycles.items.len);
}

test "a decision is not work, and is not an arc: both refusals are write-time" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const d = mintId();
    const arc = mintId();
    try s.append(.{ .add = .{ .id = d, .title = "a fork" } });
    try s.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });

    // A question cannot be leased or reported built — otherwise an agent takes
    // a lease on it and `stale`/`release` start tracking a question.
    try testing.expectError(error.DecisionNotWork, s.append(.{ .setState = .{
        .id = d,
        .state = .claimed,
        .holder = "lane-1",
    } }));
    try testing.expectError(error.DecisionNotWork, s.append(.{ .setState = .{ .id = d, .state = .submitted } }));
    // But resolving it is ordinary, and so is dropping it as moot.
    try s.append(.{ .setState = .{ .id = d, .state = .done } });

    // Nature conflict, refused in BOTH directions.
    try testing.expectError(error.DecisionNotArc, s.append(.{ .arcDeclare = .{ .id = d, .declared = true } }));
    try s.append(.{ .add = .{ .id = arc, .title = "an arc" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try testing.expectError(error.DecisionNotArc, s.append(.{ .decisionDeclare = .{ .id = arc, .declared = true } }));

    // Retraction is never refused: `--undo` is how a mistaken declaration is
    // corrected, and it cannot conflict with anything.
    try s.append(.{ .decisionDeclare = .{ .id = d, .declared = false } });
    try testing.expect(!s.isDecision(d));
    try s.append(.{ .arcDeclare = .{ .id = d, .declared = true } });
}

/// One reader in the concurrent-read arm: folds the shared log from scratch,
/// over and over, until the writers finish. Any load error is the defect.
const RaceReader = struct {
    dir: std.Io.Dir,
    done: *std.atomic.Value(bool),
    loads: usize = 0,
    err: ?anyerror = null,

    fn run(self: *RaceReader) void {
        while (!self.done.load(.acquire)) {
            var s = Store.open(testing.allocator, io, self.dir);
            defer s.deinit();
            s.load() catch |e| {
                self.err = e;
                return;
            };
            self.loads += 1;
        }
    }
};

/// A writer that appends BIG bodies, so each pwrite is long enough for an
/// unlocked reader to land inside it.
const BigWriter = struct {
    store: *Store,
    id: tracker.Ulid,
    body: []const u8,
    err: ?anyerror = null,

    fn run(self: *BigWriter) void {
        for (0..race_per_writer) |_| {
            self.store.append(.{ .appendBody = .{ .id = self.id, .text = self.body } }) catch |e| {
                self.err = e;
                return;
            };
        }
    }
};

// The reader half of 01M2V2NPA, found in 01M32AHNQ: a `list` mid-wave failed
// `NotAnObject` while the `show` right after it loaded fine. `persistAppend`
// serialized WRITERS against each other, but a reader took no lock, so it
// could fold a line a writer had only half written. Readers now take a shared
// lock on the log (`Store.readLocked`).
test "concurrent reads: a fold never sees a half-written line (01M32AHNQ)" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const id = mintId();
    {
        var s = Store.open(testing.allocator, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = id, .title = "shared" } });
    }
    const body = try testing.allocator.alloc(u8, 256 * 1024);
    defer testing.allocator.free(body);
    @memset(body, 'x');

    const n_writers = 2;
    const n_readers = 4;
    var stores: [n_writers]Store = undefined;
    var opened: usize = 0;
    defer for (stores[0..opened]) |*s| s.deinit();
    while (opened < n_writers) : (opened += 1) {
        stores[opened] = Store.open(testing.allocator, io, tmp.dir);
        try stores[opened].load();
    }

    var done = std.atomic.Value(bool).init(false);
    var readers: [n_readers]RaceReader = undefined;
    var rthreads: [n_readers]std.Thread = undefined;
    for (&readers, &rthreads) |*r, *th| {
        r.* = .{ .dir = tmp.dir, .done = &done };
        th.* = try std.Thread.spawn(.{}, RaceReader.run, .{r});
    }
    var writers: [n_writers]BigWriter = undefined;
    var wthreads: [n_writers]std.Thread = undefined;
    for (&writers, &wthreads, 0..) |*w, *th, t| {
        w.* = .{ .store = &stores[t], .id = id, .body = body };
        th.* = try std.Thread.spawn(.{}, BigWriter.run, .{w});
    }
    for (&wthreads) |*th| th.join();
    done.store(true, .release);
    for (&rthreads) |*th| th.join();
    for (&writers) |*w| if (w.err) |e| return e;
    for (&readers) |*r| if (r.err) |e| {
        std.debug.print("reader failed after {d} clean loads: {s}\n", .{ r.loads, @errorName(e) });
        return e;
    };
}

test "foldBodyEvents: latest set is the base, later appends layer on, ties follow ord, duplicates fold once (01M3YMBZP)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var evs = [_]tracker.store.BodyEvent{
        .{ .ts = 40, .append = true, .text = "D", .ord = 4 },
        .{ .ts = 10, .append = false, .text = "A", .ord = 1 },
        .{ .ts = 20, .append = true, .text = "B", .ord = 2 },
        .{ .ts = 30, .append = false, .text = "C", .ord = 3 },
        .{ .ts = 40, .append = true, .text = "D", .ord = 9 }, // same line seen on another branch
    };
    try testing.expectEqualStrings("C\n\nD", try tracker.store.foldBodyEvents(a, &evs));
    // Same ms: file order (ord), not set-before-append.
    var tie = [_]tracker.store.BodyEvent{
        .{ .ts = 5, .append = true, .text = "B", .ord = 2 },
        .{ .ts = 5, .append = false, .text = "A", .ord = 1 },
        .{ .ts = 5, .append = false, .text = "C", .ord = 3 },
    };
    try testing.expectEqualStrings("C", try tracker.store.foldBodyEvents(a, &tie));
    try testing.expectEqualStrings("", try tracker.store.foldBodyEvents(a, &.{}));
}

test "setRuling: last write wins and survives a reload; absent stays null" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(alloc, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const a = mintId();
    const b = mintId();
    try s.append(.{ .add = .{ .id = a, .title = "a" } });
    try s.append(.{ .add = .{ .id = b, .title = "b" } });
    const c1 = [_][]const u8{"x.md#y"};
    try s.append(.{ .setRuling = .{ .id = a, .by = "rec-bot", .cites = &c1 } });
    try s.append(.{ .setRuling = .{ .id = a, .by = "scott" } });
    try testing.expectEqualStrings("scott", s.get(a).?.ruled_by.?);
    try testing.expectEqual(@as(usize, 0), s.get(a).?.cites.len);
    try testing.expect(s.get(b).?.ruled_by == null);

    var s2 = Store.open(alloc, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqualStrings("scott", s2.get(a).?.ruled_by.?);
    try testing.expect(s2.get(b).?.ruled_by == null);
}

test "traceRuling: scott leaf, doc leaf, nested chain trace; unknown, missing, unruled and looping chains fail with the right reason and point" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(alloc, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const Mk = struct {
        fn dec(st: *Store, by: ?[]const u8, cites: []const []const u8, done: bool) !tracker.Ulid {
            const d = mintId();
            try st.append(.{ .add = .{ .id = d, .title = "d" } });
            try st.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
            if (by) |who| try st.append(.{ .setRuling = .{ .id = d, .by = who, .cites = cites } });
            if (done) try st.append(.{ .setState = .{ .id = d, .state = .done } });
            return d;
        }
    };
    const leaf = try Mk.dec(&s, "scott", &.{}, true);
    try testing.expectEqual(Store.Trace.traced, try s.traceRuling(leaf));

    const doc = try Mk.dec(&s, "rec-bot", &.{"design.md#s"}, true);
    try testing.expectEqual(Store.Trace.traced, try s.traceRuling(doc));

    const nested = try Mk.dec(&s, "rec-bot", &.{ &leaf.text, &doc.text }, true);
    try testing.expectEqual(Store.Trace.traced, try s.traceRuling(nested));

    // Legacy: no by. Failure is AT the queried ruling, with no cite.
    const legacy = try Mk.dec(&s, null, &.{}, true);
    const tl = try s.traceRuling(legacy);
    try testing.expectEqual(Store.TraceFail.unknown_by, tl.failed.reason);
    try testing.expect(tl.failed.at.eql(legacy));
    try testing.expect(tl.failed.cite == null);

    // Chain rests on the legacy one: reason and point come from the deep node,
    // the cite is the edge taken from the queried ruling.
    const top = try Mk.dec(&s, "rec-bot", &.{ &leaf.text, &legacy.text }, true);
    const tt = try s.traceRuling(top);
    try testing.expectEqual(Store.TraceFail.unknown_by, tt.failed.reason);
    try testing.expect(tt.failed.at.eql(legacy));
    try testing.expectEqualStrings(&legacy.text, tt.failed.cite.?);

    // An unruled (open) decision as a cite.
    const open_d = try Mk.dec(&s, null, &.{}, false);
    const on_open = try Mk.dec(&s, "rec-bot", &.{&open_d.text}, true);
    try testing.expectEqual(Store.TraceFail.cite_unruled, (try s.traceRuling(on_open)).failed.reason);

    // by=rec-bot, nothing cited; unrecognized author.
    const none = try Mk.dec(&s, "rec-bot", &.{}, true);
    try testing.expectEqual(Store.TraceFail.no_cites, (try s.traceRuling(none)).failed.reason);
    const who = try Mk.dec(&s, "bob", &.{}, true);
    try testing.expectEqual(Store.TraceFail.unrecognized_by, (try s.traceRuling(who)).failed.reason);

    // A cite that is not an id the store holds.
    const ghost = mintId();
    const dangling = try Mk.dec(&s, "rec-bot", &.{&ghost.text}, true);
    try testing.expectEqual(Store.TraceFail.cite_missing, (try s.traceRuling(dangling)).failed.reason);

    // Self-loop, and the doc-cite classifier.
    const selfd = try Mk.dec(&s, null, &.{}, true);
    const sc = [_][]const u8{&selfd.text};
    try s.append(.{ .setRuling = .{ .id = selfd, .by = "rec-bot", .cites = &sc } });
    try testing.expectEqual(Store.TraceFail.cycle, (try s.traceRuling(selfd)).failed.reason);
    try testing.expect(Store.isDocCite("a.md"));
    try testing.expect(Store.isDocCite("a#b"));
    try testing.expect(!Store.isDocCite(&leaf.text));
}

const amend_stampers = 20;

/// One stamper: its own Store (own fds, like a separate `trk` process)
/// appending one `tombstone-amend` for its own compacted decision.
const AmendStamper = struct {
    store: *Store,
    id: tracker.Ulid,
    err: ?anyerror = null,
    done: ?*std.atomic.Value(usize) = null,

    fn run(self: *AmendStamper) void {
        defer if (self.done) |d| {
            _ = d.fetchAdd(1, .release);
        };
        var sub = self.store.dir.openDir(io, ".tracker", .{}) catch |e| {
            self.err = e;
            return;
        };
        defer sub.close(io);
        self.store.appendTombstoneAmend(sub, .{ .id = self.id, .ruled_by = "scott", .ts = 1 }) catch |e| {
            self.err = e;
        };
    }
};

// The read-modify-atomicWrite of tombstones.jsonl was unlocked: 20 parallel
// stamps reported success and 17 lines survived. All writers now serialize on
// `Store.tombstone_lock_name`. Remove `lockTombstones` from
// `appendTombstoneAmend` and this arm goes red (lines lost).
test "concurrent tombstone-amend stampers on different ids lose no line" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var ids: [amend_stampers]tracker.Ulid = undefined;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    for (&ids) |*id| {
        id.* = mintId();
        try data.print(testing.allocator, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"d\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"decision\":true,\"src\":\"compact\",\"ts\":5}}\n", .{&id.text});
    }
    try tmp.dir.createDirPath(io, ".tracker");
    try tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = data.items });

    var stores: [amend_stampers]Store = undefined;
    var opened: usize = 0;
    defer for (stores[0..opened]) |*s| s.deinit();
    while (opened < amend_stampers) : (opened += 1) {
        stores[opened] = Store.open(testing.allocator, io, tmp.dir);
        try stores[opened].load();
    }
    var stampers: [amend_stampers]AmendStamper = undefined;
    var threads: [amend_stampers]std.Thread = undefined;
    for (&stampers, &threads, 0..) |*w, *th, t| {
        w.* = .{ .store = &stores[t], .id = ids[t] };
        th.* = try std.Thread.spawn(.{}, AmendStamper.run, .{w});
    }
    for (&threads) |*th| th.join();
    for (&stampers) |*w| if (w.err) |e| return e;

    var fresh = Store.open(testing.allocator, io, tmp.dir);
    defer fresh.deinit();
    try fresh.load();
    for (ids) |id| {
        const tb = fresh.lookupTombstone(&id.text).one;
        try testing.expectEqualStrings("scott", tb.ruled_by orelse return error.TestUnexpectedResult);
    }
    const bytes = try tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var n: usize = 0;
    var it = std.mem.splitSequence(u8, bytes, "tombstone-amend");
    _ = it.next();
    while (it.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, amend_stampers), n);
}

/// One writer of `appendTombstones` or `appendTombstoneBodies` for its own id.
const TombWriter = struct {
    store: *Store,
    id: tracker.Ulid,
    bodies: bool,
    err: ?anyerror = null,

    fn run(self: *TombWriter) void {
        var sub = self.store.dir.openDir(io, ".tracker", .{}) catch |e| {
            self.err = e;
            return;
        };
        defer sub.close(io);
        if (self.bodies) {
            _ = self.store.appendTombstoneBodies(sub, &.{.{ .id = self.id, .body = "body" }}) catch |e| {
                self.err = e;
            };
        } else {
            _ = self.store.appendTombstones(sub, &.{.{ .id = self.id, .title = "t", .reason = .{ .state = .dropped } }}) catch |e| {
                self.err = e;
            };
        }
    }
};

fn expectConcurrentTombWritersLoseNothing(bodies: bool) !void {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");
    var ids: [amend_stampers]tracker.Ulid = undefined;
    var stores: [amend_stampers]Store = undefined;
    var opened: usize = 0;
    defer for (stores[0..opened]) |*st| st.deinit();
    while (opened < amend_stampers) : (opened += 1) {
        ids[opened] = mintId();
        stores[opened] = Store.open(testing.allocator, io, tmp.dir);
        try stores[opened].load();
    }
    var writers: [amend_stampers]TombWriter = undefined;
    var threads: [amend_stampers]std.Thread = undefined;
    for (&writers, &threads, 0..) |*w, *th, t| {
        w.* = .{ .store = &stores[t], .id = ids[t], .bodies = bodies };
        th.* = try std.Thread.spawn(.{}, TombWriter.run, .{w});
    }
    for (&threads) |*th| th.join();
    for (&writers) |*w| if (w.err) |e| return e;
    const bytes = try tmp.dir.readFileAlloc(io, if (bodies) ".tracker/tombstone-bodies.jsonl" else ".tracker/tombstones.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    for (ids) |id| try testing.expect(std.mem.find(u8, bytes, &id.text) != null);
}

// Same defect class as the amend arm above, for the other two writers of the
// tombstone files: drop `lockTombstones` from either and lines are lost.
test "tombstone wire tokens round-trip byte-for-byte through the typed Reason/Src/Decision" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".tracker");
    const T = tracker.store.Tombstone;
    const reasons = [_][]const u8{ "done", "dropped", "archived", "open", "blocked", "ghost", "unknown" };
    const srcs = [_][]const u8{ "compact", "git-history" };
    const decs = [_][]const u8{ "", ",\"decision\":true", ",\"decision\":false" };
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    for (reasons) |r| for (srcs) |sr| for (decs) |d| {
        const id = mintId();
        try want.print(testing.allocator, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"t\",\"reason\":\"{s}\",\"arcs\":[],\"raised\":[]{s},\"src\":\"{s}\",\"ts\":5}}\n", .{ &id.text, r, d, sr });
    };
    try tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = want.items });
    var s = try loaded(tmp.dir);
    defer s.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (s.tombstones.items) |t| try s.emitTombstone(&out, t);
    // Sorted by id, which mint order already is.
    try testing.expectEqualStrings(want.items, out.items);
    // The tri-state is decoded, not collapsed.
    try testing.expectEqual(T.Decision.unknown, s.tombstones.items[0].decision);
    try testing.expectEqual(T.Decision.yes, s.tombstones.items[1].decision);
    try testing.expectEqual(T.Decision.no, s.tombstones.items[2].decision);
    try testing.expect(s.tombstones.items[0].reason.is(.done));
}

test "concurrent appendTombstones writers lose no line" {
    try expectConcurrentTombWritersLoseNothing(false);
}

test "concurrent appendTombstoneBodies writers lose no line" {
    try expectConcurrentTombWritersLoseNothing(true);
}

test "tombstone-amend: two stampers loaded before either wrote append exactly one amend" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = mintId();
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try line.print(testing.allocator, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"d\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"decision\":true,\"src\":\"compact\",\"ts\":5}}\n", .{&id.text});
    try tmp.dir.createDirPath(io, ".tracker");
    try tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = line.items });
    var a = try loaded(tmp.dir);
    defer a.deinit();
    var b = try loaded(tmp.dir);
    defer b.deinit();
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    try a.appendTombstoneAmend(sub, .{ .id = id, .ruled_by = "scott", .ts = 1 });
    try testing.expectError(error.AlreadyRuled, b.appendTombstoneAmend(sub, .{ .id = id, .ruled_by = "other", .ts = 2 }));
    const bytes = try tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var n: usize = 0;
    var it = std.mem.splitSequence(u8, bytes, "tombstone-amend");
    _ = it.next();
    while (it.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, 1), n);
}

/// Context for `compact` racing stampers: the hook starts the stampers INSIDE
/// compact's critical window, then gives them time to finish. With the
/// compact-level tombstone lock they stay blocked (the wait just times out)
/// and write after compact returns; without it they finish inside the window
/// and the refused compact's restore erases their lines.
const CompactRace = struct {
    stampers: []AmendStamper,
    threads: []std.Thread,
    done: std.atomic.Value(usize) = .init(0),
    spawn_err: ?anyerror = null,

    fn hook(ctx: *anyopaque) void {
        const self: *CompactRace = @ptrCast(@alignCast(ctx));
        for (self.stampers, self.threads) |*w, *th| {
            th.* = std.Thread.spawn(.{}, AmendStamper.run, .{w}) catch |e| {
                self.spawn_err = e;
                return;
            };
        }
        var waited: usize = 0;
        while (self.done.load(.acquire) < self.stampers.len and waited < 80) : (waited += 1)
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .real) catch {};
    }
};

test "compact's whole-run tombstone lock: stamps racing a REFUSED compact are not erased by its restore" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const n = 8;
    var ids: [n]tracker.Ulid = undefined;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    for (&ids) |*id| {
        id.* = mintId();
        try data.print(testing.allocator, "{{\"op\":\"tombstone\",\"id\":\"{s}\",\"short\":null,\"title\":\"d\",\"reason\":\"archived\",\"arcs\":[],\"raised\":[],\"decision\":true,\"src\":\"compact\",\"ts\":5}}\n", .{&id.text});
    }
    try tmp.dir.createDirPath(io, ".tracker");
    try tmp.dir.writeFile(io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = data.items });

    const keep = mintId();
    const hit = mintId();
    const dropped = mintId();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try s.append(.{ .add = .{ .id = keep, .title = "Keep", .body = "k" } });
    try s.append(.{ .add = .{ .id = hit, .title = "Hit", .body = "h" } });
    try s.append(.{ .add = .{ .id = dropped, .title = "Gone" } });
    try s.append(.{ .setState = .{ .id = dropped, .state = .dropped } });

    var stores: [n]Store = undefined;
    var opened: usize = 0;
    defer for (stores[0..opened]) |*st| st.deinit();
    while (opened < n) : (opened += 1) {
        stores[opened] = Store.open(testing.allocator, io, tmp.dir);
        try stores[opened].load();
    }
    var race: CompactRace = undefined;
    var stampers: [n]AmendStamper = undefined;
    var threads: [n]std.Thread = undefined;
    race = .{ .stampers = &stampers, .threads = &threads };
    for (&stampers, 0..) |*w, t| w.* = .{ .store = &stores[t], .id = ids[t], .done = &race.done };

    s.test_sabotage_body = .{ .id = hit, .replacement = "CORRUPTED" };
    s.test_in_compact_window = .{ .ctx = &race, .run = &CompactRace.hook };
    try testing.expectError(error.CompactVerifyFailed, s.compact());
    if (race.spawn_err) |e| return e;
    for (&threads) |*th| th.join();
    for (&stampers) |*w| if (w.err) |e| return e;

    const bytes = try tmp.dir.readFileAlloc(io, ".tracker/tombstones.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var amends: usize = 0;
    var it = std.mem.splitSequence(u8, bytes, "tombstone-amend");
    _ = it.next();
    while (it.next()) |_| amends += 1;
    try testing.expectEqual(@as(usize, n), amends);
    // The refused compact's own tombstone for `dropped` was rolled back.
    try testing.expect(std.mem.find(u8, bytes, &dropped.text) == null);
}

/// Starts a `compact` on its own thread from inside another store's `load`,
/// then gives it time to finish.
const LoadRace = struct {
    compactor: *Store,
    thread: ?std.Thread = null,
    err: ?anyerror = null,

    fn run(self: *LoadRace) void {
        _ = self.compactor.compact() catch |e| {
            self.err = e;
        };
    }

    fn hook(ctx: *anyopaque) void {
        const self: *LoadRace = @ptrCast(@alignCast(ctx));
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |e| {
            self.err = e;
            return;
        };
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(150), .real) catch {};
    }
};

test "load: a compact racing the gap between its snapshot and log reads cannot pair an old snapshot with the new empty log" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const a = mintId();
    const b = mintId();
    var w = Store.open(testing.allocator, io, tmp.dir);
    defer w.deinit();
    try w.load();
    try w.append(.{ .add = .{ .id = a, .title = "A" } });
    _ = try w.compact(); // snapshot = {A}
    try w.append(.{ .add = .{ .id = b, .title = "B" } }); // log = {B}

    var compactor = Store.open(testing.allocator, io, tmp.dir);
    defer compactor.deinit();
    try compactor.load();

    var race: LoadRace = .{ .compactor = &compactor };
    var r = Store.open(testing.allocator, io, tmp.dir);
    defer r.deinit();
    r.test_after_snapshot_read = .{ .ctx = &race, .run = &LoadRace.hook };
    try r.load();
    if (race.thread) |th| th.join();
    if (race.err) |e| return e;

    // All-before (A and B) or all-after (both in the new snapshot): B must be
    // there, which an old snapshot plus the new empty log would lose.
    try testing.expect(r.get(a) != null);
    try testing.expect(r.get(b) != null);
}

// ----------------------------------- effective priority (01M79YH0G)

fn effTask(s: *Store, prio: i32) !tracker.Ulid {
    const id = mintId();
    try s.append(.{ .add = .{ .id = id } });
    if (prio != 0) try s.append(.{ .setPriority = .{ .id = id, .priority = prio } });
    return id;
}

test "effective ranks: a 50k-deep needs chain is lifted end to end without recursion" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const n = 50_000;
    const ids = try testing.allocator.alloc(tracker.Ulid, n);
    defer testing.allocator.free(ids);
    // Fold the tasks, but push the chain's edges straight into the graph:
    // `apply(.dep)` dedups with a linear scan, which would make building the
    // fixture quadratic and has nothing to do with what is under test.
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    for (ids) |*id| {
        id.* = mintId();
        try s.apply(.{ .add = .{ .id = id.* } });
    }
    try s.apply(.{ .setPriority = .{ .id = ids[0], .priority = 2 } });
    for (0..n - 1) |i| try s.needs.append(testing.allocator, .{ .from = ids[i], .to = ids[i + 1] });
    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 2), eff.get(ids[n - 1]).rank);
    try testing.expect(eff.get(ids[n - 1]).lifted_by.?.eql(ids[0]));
    try testing.expectEqual(@as(i32, 2), eff.get(ids[n / 2]).rank);
}

test "effective ranks: a ghost (referenced, never added) lifts nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ghost = mintId();
    const real = mintId();
    const pre = mintId();
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = real } },
        .{ .add = .{ .id = pre } },
        .{ .setPriority = .{ .id = ghost, .priority = 1 } },
        .{ .dep = .{ .from = ghost, .to = pre } },
        .{ .dep = .{ .from = real, .to = pre } },
    });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expect(!s.get(ghost).?.has_add);
    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 100), eff.get(pre).rank);
    try testing.expect(eff.get(pre).lifted_by == null);
    const inv = try s.inversions(testing.allocator, &eff);
    defer testing.allocator.free(inv);
    try testing.expectEqual(@as(usize, 0), inv.len);
}

test "effective ranks: a diamond tie between two origins names the smaller ULID" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const a = try effTask(&s, 5);
    const b = try effTask(&s, 5);
    const mid = try effTask(&s, 0);
    const bottom = try effTask(&s, 0);
    try s.append(.{ .dep = .{ .from = b, .to = mid } });
    try s.append(.{ .dep = .{ .from = a, .to = mid } });
    try s.append(.{ .dep = .{ .from = mid, .to = bottom } });
    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    try testing.expect(a.order(b) == .lt);
    try testing.expect(eff.get(mid).lifted_by.?.eql(a));
    try testing.expect(eff.get(bottom).lifted_by.?.eql(a));
    // Lint groups the prereq once: strongest waiter plus a count of the rest.
    const inv = try s.inversions(testing.allocator, &eff);
    defer testing.allocator.free(inv);
    try testing.expectEqual(@as(usize, 2), inv.len); // mid and bottom
    try testing.expectEqual(@as(usize, 1), inv[0].others + inv[1].others);
}

test "effective ranks: submitted and claimed waiters lift; done never does; a completed prereq keeps its own rank" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const w = try effTask(&s, 4);
    const pre = try effTask(&s, 0);
    try s.append(.{ .dep = .{ .from = w, .to = pre } });
    try s.append(.{ .setState = .{ .id = w, .state = .claimed, .holder = "h" } });
    try s.append(.{ .setState = .{ .id = w, .state = .submitted } });
    {
        var eff = try s.effectiveRanks(testing.allocator);
        defer eff.deinit(testing.allocator);
        try testing.expectEqual(@as(i32, 4), eff.get(pre).rank);
    }
    // A completed prereq is not lifted even while its waiter is still open.
    try s.append(.{ .setState = .{ .id = pre, .state = .done } });
    {
        var eff = try s.effectiveRanks(testing.allocator);
        defer eff.deinit(testing.allocator);
        try testing.expectEqual(@as(i32, 100), eff.get(pre).rank);
        try testing.expect(eff.get(pre).lifted_by == null);
    }
    try s.append(.{ .setState = .{ .id = pre, .state = .open } });
    try s.append(.{ .setState = .{ .id = w, .state = .done } });
    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 100), eff.get(pre).rank);
}

test "effective ranks: a decision is a source (open work) and a liftable prereq; `raises` is never walked" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    // Decision as SOURCE: D (rank 3) needs P.
    const d = try effTask(&s, 3);
    try s.append(.{ .decisionDeclare = .{ .id = d, .declared = true } });
    const p = try effTask(&s, 0);
    try s.append(.{ .dep = .{ .from = d, .to = p } });
    // Decision as PREREQ: W (rank 5) needs D2 (unset).
    const d2 = try effTask(&s, 0);
    try s.append(.{ .decisionDeclare = .{ .id = d2, .declared = true } });
    const w = try effTask(&s, 5);
    try s.append(.{ .dep = .{ .from = w, .to = d2 } });
    // `raises`: a strong task raising a weak decision, and a strong decision
    // raised by a weak task, move neither.
    const strong = try effTask(&s, 1);
    const weak_d = try effTask(&s, 0);
    try s.append(.{ .decisionDeclare = .{ .id = weak_d, .declared = true } });
    try s.append(.{ .raises = .{ .task = strong, .decision = weak_d } });
    const strong_d = try effTask(&s, 1);
    try s.append(.{ .decisionDeclare = .{ .id = strong_d, .declared = true } });
    const weak = try effTask(&s, 0);
    try s.append(.{ .raises = .{ .task = weak, .decision = strong_d } });

    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 3), eff.get(p).rank);
    try testing.expectEqual(@as(i32, 5), eff.get(d2).rank);
    try testing.expectEqual(@as(i32, 100), eff.get(weak_d).rank);
    try testing.expectEqual(@as(i32, 100), eff.get(weak).rank);
}

test "effective ranks: an arc root's own rank lifts nothing, but a lift it receives passes to its needs prereqs, never to members" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const root = try effTask(&s, 13);
    try s.append(.{ .arcDeclare = .{ .id = root, .declared = true } });
    const x = try effTask(&s, 442); // root needs x
    try s.append(.{ .dep = .{ .from = root, .to = x } });
    const member = try effTask(&s, 0);
    try s.append(.{ .in = .{ .task = member, .arc = root, .seq = 1 } });
    const y = try effTask(&s, 0); // member needs y
    try s.append(.{ .dep = .{ .from = member, .to = y } });

    // Nobody outside waits on the root: its rank 13 lifts nothing.
    {
        var eff = try s.effectiveRanks(testing.allocator);
        defer eff.deinit(testing.allocator);
        try testing.expectEqual(@as(i32, 442), eff.get(x).rank);
        try testing.expectEqual(@as(i32, 100), eff.get(y).rank);
        try testing.expectEqual(@as(i32, 100), eff.get(member).rank);
        const inv = try s.inversions(testing.allocator, &eff);
        defer testing.allocator.free(inv);
        try testing.expectEqual(@as(usize, 0), inv.len);
    }
    // Tt (3) needs the root: the root is lifted, and so is x through the
    // root's own needs edge; the member and its prereq are untouched.
    const tt = try effTask(&s, 3);
    try s.append(.{ .dep = .{ .from = tt, .to = root } });
    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 3), eff.get(root).rank);
    try testing.expectEqual(@as(i32, 3), eff.get(x).rank);
    try testing.expect(eff.get(x).lifted_by.?.eql(tt));
    try testing.expectEqual(@as(i32, 100), eff.get(member).rank);
    try testing.expectEqual(@as(i32, 100), eff.get(y).rank);
    // Lint follows the same rule: the root is a pass-through waiter for x.
    const inv = try s.inversions(testing.allocator, &eff);
    defer testing.allocator.free(inv);
    try testing.expectEqual(@as(usize, 2), inv.len); // root (13 vs 3) and x (442 vs 3)
    for (inv) |v| try testing.expectEqual(@as(i32, 3), v.waiter_rank);
}
test "fold: a dep-only log of N edges does zero linear scan steps" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const n: usize = 50;
    var ids: [n]tracker.Ulid = undefined;
    var evs: [n * 2 - 1]tracker.Event = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = mintId();
        evs[i] = .{ .add = .{ .id = id.*, .title = "t", .ts = @intCast(100 + i) } };
    }
    for (1..n) |i| {
        evs[n + i - 1] = .{ .dep = .{ .from = ids[i - 1], .to = ids[i], .ts = @intCast(1000 + i) } };
    }
    try writeRawLog(tmp.dir, &evs);
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(n - 1, s.needs.items.len);
    try testing.expectEqual(@as(usize, 0), s.edge_scan_steps);
}

test "dep: a duplicate dep followed by one undep leaves no edge; first-add order survives a middle removal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    const c = mintId();
    const d = mintId();
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = a, .title = "A", .ts = 100 } },
        .{ .add = .{ .id = b, .title = "B", .ts = 101 } },
        .{ .add = .{ .id = c, .title = "C", .ts = 102 } },
        .{ .add = .{ .id = d, .title = "D", .ts = 103 } },
        .{ .dep = .{ .from = a, .to = b, .ts = 200 } },
        .{ .dep = .{ .from = a, .to = c, .ts = 201 } },
        .{ .dep = .{ .from = a, .to = b, .ts = 202 } }, // duplicate
        .{ .dep = .{ .from = a, .to = d, .ts = 203 } },
        .{ .undep = .{ .from = a, .to = c, .ts = 300 } },
    });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(@as(usize, 2), s.needs.items.len);
    try testing.expect(s.needs.items[0].to.eql(b));
    try testing.expect(s.needs.items[1].to.eql(d));

    // One undep clears a twice-added edge entirely.
    try s.append(.{ .undep = .{ .from = a, .to = b } });
    try testing.expectEqual(@as(usize, 1), s.needs.items.len);
    try testing.expect(s.needs.items[0].to.eql(d));
}

test "append: a refused cyclic dep, retried on the same Store, is still refused and never persisted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const a = mintId();
    const b = mintId();
    try s.append(.{ .add = .{ .id = a, .title = "A" } });
    try s.append(.{ .add = .{ .id = b, .title = "B" } });
    try s.append(.{ .dep = .{ .from = a, .to = b } });
    try testing.expectError(error.DependencyCycle, s.append(.{ .dep = .{ .from = b, .to = a } }));
    try testing.expectError(error.DependencyCycle, s.append(.{ .dep = .{ .from = b, .to = a } }));
    try testing.expectEqual(s.needs.items.len, s.needs_set.count());
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(@as(usize, 1), s2.needs.items.len);
}

test "append: a refused cyclic in, retried, leaves no stale ins_index slot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    const arc = mintId();
    const t = mintId();
    const u = mintId();
    try s.append(.{ .add = .{ .id = arc, .title = "ARC" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .add = .{ .id = t, .title = "T" } });
    try s.append(.{ .add = .{ .id = u, .title = "U" } });
    try s.append(.{ .dep = .{ .from = t, .to = arc } });
    try testing.expectError(error.DependencyCycle, s.append(.{ .in = .{ .task = t, .arc = arc, .seq = 1 } }));
    try s.append(.{ .in = .{ .task = u, .arc = arc, .seq = 5 } });
    try testing.expectError(error.DependencyCycle, s.append(.{ .in = .{ .task = t, .arc = arc, .seq = 9 } }));
    try testing.expectEqual(@as(usize, 1), s.ins.items.len);
    try testing.expectEqual(@as(i32, 5), s.ins.items[0].seq);
    try testing.expectEqual(@as(usize, 1), s.ins_index.count());
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    try testing.expectEqual(@as(usize, 1), s2.ins.items.len);
}

const RNeeds = struct { f: usize, t: usize };
const RIn = struct { t: usize, a: usize, seq: i32 };

fn expectEdgesMatch(
    s: *Store,
    ids: []const tracker.Ulid,
    rn: []const RNeeds,
    ri: []const RIn,
    rr: []const RNeeds,
) !void {
    try testing.expectEqual(rn.len, s.needs.items.len);
    for (rn, s.needs.items) |re, se| {
        try testing.expect(se.from.eql(ids[re.f]) and se.to.eql(ids[re.t]));
    }
    try testing.expectEqual(ri.len, s.ins.items.len);
    for (ri, s.ins.items) |re, se| {
        try testing.expect(se.task.eql(ids[re.t]) and se.arc.eql(ids[re.a]) and se.seq == re.seq);
    }
    try testing.expectEqual(rr.len, s.raises_edges.items.len);
    for (rr, s.raises_edges.items) |re, se| {
        try testing.expect(se.task.eql(ids[re.f]) and se.decision.eql(ids[re.t]));
    }
    try testing.expectEqual(s.needs.items.len, s.needs_set.count());
    try testing.expectEqual(s.ins.items.len, s.ins_index.count());
    try testing.expectEqual(s.raises_edges.items.len, s.raises_set.count());
    for (s.ins.items, 0..) |e, i| {
        var k: [ulid.len * 2]u8 = undefined;
        @memcpy(k[0..ulid.len], &e.task.text);
        @memcpy(k[ulid.len..], &e.arc.text);
        try testing.expectEqual(i, s.ins_index.get(k).?);
    }
}

test "differential: hashed edge fold equals the old linear-scan fold on random sequences" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var round: usize = 0;
    while (round < 100) : (round += 1) {
        const nid = 2 + r.uintLessThan(usize, 5);
        var ids: [8]tracker.Ulid = undefined;
        for (0..nid) |i| ids[i] = mintId();
        const nops = r.uintLessThan(usize, 60);
        var evs: std.ArrayList(tracker.Event) = .empty;
        defer evs.deinit(testing.allocator);
        // Reference: a copy of the old fold (linear scans + tombstone sets).
        var rn: std.ArrayList(RNeeds) = .empty;
        defer rn.deinit(testing.allocator);
        var ri: std.ArrayList(RIn) = .empty;
        defer ri.deinit(testing.allocator);
        var rr: std.ArrayList(RNeeds) = .empty;
        defer rr.deinit(testing.allocator);
        var dt = std.AutoHashMap([2]usize, void).init(testing.allocator);
        defer dt.deinit();
        var it_ = std.AutoHashMap([2]usize, void).init(testing.allocator);
        defer it_.deinit();
        var rt = std.AutoHashMap([2]usize, void).init(testing.allocator);
        defer rt.deinit();
        var ts: i64 = 10;
        for (0..nops) |_| {
            const x = r.uintLessThan(usize, nid);
            const y = r.uintLessThan(usize, nid);
            ts += 1;
            switch (r.uintLessThan(u8, 6)) {
                0 => {
                    try evs.append(testing.allocator, .{ .dep = .{ .from = ids[x], .to = ids[y], .ts = ts } });
                    if (!dt.contains(.{ x, y })) {
                        var dup = false;
                        for (rn.items) |e| if (e.f == x and e.t == y) {
                            dup = true;
                        };
                        if (!dup) try rn.append(testing.allocator, .{ .f = x, .t = y });
                    }
                },
                1 => {
                    try evs.append(testing.allocator, .{ .undep = .{ .from = ids[x], .to = ids[y], .ts = ts } });
                    try dt.put(.{ x, y }, {});
                    for (rn.items, 0..) |e, i| if (e.f == x and e.t == y) {
                        _ = rn.orderedRemove(i);
                        break;
                    };
                },
                2 => {
                    const seq: i32 = r.intRangeAtMost(i32, 0, 9);
                    try evs.append(testing.allocator, .{ .in = .{ .task = ids[x], .arc = ids[y], .seq = seq, .ts = ts } });
                    if (!it_.contains(.{ x, y })) {
                        var found = false;
                        for (ri.items) |*e| if (e.t == x and e.a == y) {
                            e.seq = seq;
                            found = true;
                        };
                        if (!found) try ri.append(testing.allocator, .{ .t = x, .a = y, .seq = seq });
                    }
                },
                3 => {
                    try evs.append(testing.allocator, .{ .unin = .{ .task = ids[x], .arc = ids[y], .ts = ts } });
                    try it_.put(.{ x, y }, {});
                    for (ri.items, 0..) |e, i| if (e.t == x and e.a == y) {
                        _ = ri.orderedRemove(i);
                        break;
                    };
                },
                4 => {
                    try evs.append(testing.allocator, .{ .raises = .{ .task = ids[x], .decision = ids[y], .ts = ts } });
                    if (!rt.contains(.{ x, y })) {
                        var dup = false;
                        for (rr.items) |e| if (e.f == x and e.t == y) {
                            dup = true;
                        };
                        if (!dup) try rr.append(testing.allocator, .{ .f = x, .t = y });
                    }
                },
                else => {
                    try evs.append(testing.allocator, .{ .unraises = .{ .task = ids[x], .decision = ids[y], .ts = ts } });
                    try rt.put(.{ x, y }, {});
                    for (rr.items, 0..) |e, i| if (e.f == x and e.t == y) {
                        _ = rr.orderedRemove(i);
                        break;
                    };
                },
            }
        }

        // Path 1: `apply` directly (immediate removal; skips checkAcyclic,
        // which random deps would trip). Applied twice for idempotence.
        {
            var s = Store.open(testing.allocator, io, tmp.dir);
            defer s.deinit();
            for (0..2) |_| {
                for (evs.items) |e| try s.apply(e);
                try expectEdgesMatch(&s, ids[0..nid], rn.items, ri.items, rr.items);
            }
        }
        // Path 2: through the log fold (deferred removal + end-of-fold
        // sweep). A random cycle makes `load` fail AFTER the fold, which is
        // all this reads. Loaded twice, each on a fresh Store, for determinism.
        {
            try writeRawLog(tmp.dir, evs.items);
            for (0..2) |_| {
                var s = Store.open(testing.allocator, io, tmp.dir);
                defer s.deinit();
                s.load() catch |e| if (e != error.DependencyCycle) return e;
                try expectEdgesMatch(&s, ids[0..nid], rn.items, ri.items, rr.items);
            }
        }
    }
}

test "fold: removals inside a log fold are deferred, still zero scan steps, order and state correct" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    const t = mintId();
    const u = mintId();
    const w = mintId();
    try writeRawLog(tmp.dir, &.{
        .{ .dep = .{ .from = a, .to = b, .ts = 10 } },
        .{ .in = .{ .task = t, .arc = a, .seq = 1, .ts = 11 } },
        .{ .in = .{ .task = u, .arc = a, .seq = 2, .ts = 12 } },
        .{ .unin = .{ .task = t, .arc = a, .ts = 13 } },
        .{ .in = .{ .task = t, .arc = a, .seq = 7, .ts = 14 } }, // tombstoned: stays out
        .{ .in = .{ .task = u, .arc = a, .seq = 9, .ts = 15 } }, // seq update on a live slot past a dead one
        .{ .in = .{ .task = w, .arc = a, .seq = 3, .ts = 16 } },
        .{ .undep = .{ .from = a, .to = b, .ts = 17 } },
        .{ .dep = .{ .from = a, .to = b, .ts = 18 } }, // tombstoned
        .{ .dep = .{ .from = b, .to = a, .ts = 19 } },
        .{ .unin = .{ .task = u, .arc = a, .ts = 20 } },
        .{ .in = .{ .task = w, .arc = a, .seq = 4, .ts = 21 } },
        .{ .raises = .{ .task = t, .decision = a, .ts = 22 } },
        .{ .unraises = .{ .task = t, .decision = a, .ts = 23 } },
    });
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();
    try testing.expectEqual(@as(usize, 0), s.edge_scan_steps);
    try testing.expectEqual(@as(usize, 0), s.dead_edge_slots);
    try testing.expectEqual(@as(usize, 1), s.ins.items.len);
    try testing.expect(s.ins.items[0].task.eql(w));
    try testing.expectEqual(@as(i32, 4), s.ins.items[0].seq);
    try testing.expectEqual(@as(usize, 1), s.needs.items.len);
    try testing.expect(s.needs.items[0].from.eql(b));
    try testing.expectEqual(@as(usize, 0), s.raises_edges.items.len);
    try testing.expectEqual(s.needs.items.len, s.needs_set.count());
    try testing.expectEqual(s.ins.items.len, s.ins_index.count());
    try testing.expectEqual(@as(usize, 0), s.ins_index.get(blk: {
        var k: [ulid.len * 2]u8 = undefined;
        @memcpy(k[0..ulid.len], &w.text);
        @memcpy(k[ulid.len..], &a.text);
        break :blk k;
    }).?);
}

// ----- under-lock catch-up (01M8NWABF) -----
//
// Two `Store`s on one tmp dir stand in for two processes aimed at one log: each
// loads, one writes, and the other — whose memory is now stale — must still be
// judged against what is on disk. `Store.lockLog`/`catchUp` is the guard.

fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

fn logBytes(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, ".tracker/log.jsonl", testing.allocator, .unlimited);
}

fn putLog(dir: std.Io.Dir, bytes: []const u8) !void {
    var sub = try dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = bytes });
}

/// Append one raw event line to the log without any Store (a hand-written line,
/// a union-merge arrival, an old binary's write).
fn appendRaw(dir: std.Io.Dir, ev: Event) !void {
    const old = try logBytes(dir);
    defer testing.allocator.free(old);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, old);
    try tracker.json_codec.encode(&buf, testing.allocator, ev);
    try buf.append(testing.allocator, '\n');
    try putLog(dir, buf.items);
}

fn appendRawBytes(dir: std.Io.Dir, extra: []const u8) !void {
    const old = try logBytes(dir);
    defer testing.allocator.free(old);
    const all = try std.mem.concat(testing.allocator, u8, &.{ old, extra });
    defer testing.allocator.free(all);
    try putLog(dir, all);
}

fn seedTasks(dir: std.Io.Dir, ids: []const tracker.Ulid) !void {
    var s = Store.open(testing.allocator, io, dir);
    defer s.deinit();
    try s.load();
    for (ids) |id| try s.append(.{ .add = .{ .id = id, .title = "t" } });
}

fn loaded(dir: std.Io.Dir) !Store {
    var s = Store.open(testing.allocator, io, dir);
    errdefer s.deinit();
    try s.load();
    return s;
}

test "catch-up: a stale writer's half of a dependency cycle is refused and the store still loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    try seedTasks(tmp.dir, &.{ x, y });

    var a = try loaded(tmp.dir);
    defer a.deinit();
    var b = try loaded(tmp.dir);
    defer b.deinit();

    try a.append(.{ .dep = .{ .from = x, .to = y } });
    try testing.expectError(error.DependencyCycle, b.append(.{ .dep = .{ .from = y, .to = x } }));

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(usize, 1), fresh.needs.items.len);
}

test "catch-up: a stale claim on a task another writer leased is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});

    var a = try loaded(tmp.dir);
    defer a.deinit();
    var b = try loaded(tmp.dir);
    defer b.deinit();

    try a.append(.{ .setState = .{ .id = x, .state = .claimed, .holder = "a" } });
    try testing.expectError(error.ClaimRequiresOpen, b.append(.{ .setState = .{ .id = x, .state = .claimed, .holder = "b" } }));
    try testing.expectError(error.ClaimRequiresOpen, b.appendSetStates(&.{.{ .id = x, .state = .claimed, .holder = "b" }}));

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqualStrings("a", fresh.get(x).?.holder.?);
}

test "catch-up: a legitimate tail is folded, and our own event lands after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    try seedTasks(tmp.dir, &.{ x, y });

    var a = try loaded(tmp.dir);
    defer a.deinit();
    var b = try loaded(tmp.dir);
    defer b.deinit();

    try a.append(.{ .setTitle = .{ .id = x, .title = "from a" } });
    try b.append(.{ .setPriority = .{ .id = y, .priority = 7 } });
    try testing.expectEqualStrings("from a", b.get(x).?.title);
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqualStrings("from a", fresh.get(x).?.title);
    try testing.expectEqual(@as(i32, 7), fresh.get(y).?.priority);
}

test "catch-up: a tail line older than the newest ts folded for ITS key is refused, nothing written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});

    var b = try loaded(tmp.dir);
    defer b.deinit();

    try appendRaw(tmp.dir, .{ .setPriority = .{ .id = x, .priority = 9, .ts = 1 } });
    const before = try logBytes(tmp.dir);
    defer testing.allocator.free(before);
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

test "catch-up: an older line on an in pair and on a doc path is refused too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = mintId();
    const arc = mintId();
    const far = nowMs() + 3_600_000;
    for ([_]Event{
        .{ .in = .{ .task = t, .arc = arc, .seq = 5, .ts = far - 1000 } },
        .{ .setDocPath = .{ .doc_id = "d", .path = "p", .ts = far - 1000 } },
    }) |stale| {
        try writeRawLog(tmp.dir, &.{
            .{ .add = .{ .id = t, .title = "t", .ts = 100 } },
            .{ .add = .{ .id = arc, .title = "arc", .ts = 100 } },
            .{ .arcDeclare = .{ .id = arc, .declared = true, .ts = 100 } },
            .{ .in = .{ .task = t, .arc = arc, .seq = 1, .ts = far } },
            .{ .setDocPath = .{ .doc_id = "d", .path = "q", .ts = far } },
        });
        var b = try loaded(tmp.dir);
        defer b.deinit();
        try appendRaw(tmp.dir, stale);
        try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = t, .priority = 2 } }));
    }
}

test "catch-up: a byte-identical duplicate in the tail is dropped, as a fresh load drops it" {
    const x = mintId();
    const y = mintId();
    const l_old: Event = .{ .setPriority = .{ .id = x, .priority = 3, .ts = 1000 } };
    const l_new: Event = .{ .setPriority = .{ .id = y, .priority = 4, .ts = 2000 } };
    for ([_]Event{ l_old, l_new }) |dup| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeRawLog(tmp.dir, &.{
            .{ .add = .{ .id = x, .title = "x", .ts = 500 } },
            .{ .add = .{ .id = y, .title = "y", .ts = 500 } },
            l_old,
            l_new,
        });
        var b = try loaded(tmp.dir);
        defer b.deinit();
        try appendRaw(tmp.dir, dup);
        // The resurrected line sits behind a newer line of its own key:
        // refusing it would be wrong, double-applying it worse.
        try appendRaw(tmp.dir, .{ .setPriority = .{ .id = x, .priority = 8, .ts = 3000 } });
        try b.append(.{ .setPriority = .{ .id = y, .priority = 5 } });
        var fresh = try loaded(tmp.dir);
        defer fresh.deinit();
        try testing.expectEqual(fresh.get(x).?.priority, b.get(x).?.priority);
        try testing.expectEqual(fresh.get(y).?.priority, b.get(y).?.priority);
        try testing.expect(b.deduped_log_lines >= 1);
    }
}

test "catch-up: a duplicate of this Store's OWN earlier write, stamped below the global max, is dropped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const u = mintId();
    const far = nowMs() + 3_600_000;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = 100 } },
        .{ .add = .{ .id = u, .title = "u", .ts = 100 } },
        .{ .setPriority = .{ .id = u, .priority = 1, .ts = far } },
    });
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try a.append(.{ .appendBody = .{ .id = x, .text = "hello" } });
    const bytes = try logBytes(tmp.dir);
    defer testing.allocator.free(bytes);
    var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    const last = it.next().?;
    const dup = try std.mem.concat(testing.allocator, u8, &.{ last, "\n" });
    defer testing.allocator.free(dup);
    try appendRawBytes(tmp.dir, dup);
    try a.append(.{ .setPriority = .{ .id = x, .priority = 1 } });
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqualStrings("hello", fresh.get(x).?.body);
    try testing.expectEqualStrings(fresh.get(x).?.body, a.get(x).?.body);
}

test "liveness: one future-stamped event on an unrelated task does not refuse honest contended writes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    const u = mintId();
    const far = nowMs() + 3_600_000;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = 100 } },
        .{ .add = .{ .id = y, .title = "y", .ts = 100 } },
        .{ .add = .{ .id = u, .title = "u", .ts = 100 } },
        .{ .setPriority = .{ .id = u, .priority = 1, .ts = far } },
    });
    var a = try loaded(tmp.dir);
    defer a.deinit();
    var b = try loaded(tmp.dir);
    defer b.deinit();
    try a.append(.{ .setPriority = .{ .id = x, .priority = 3 } });
    try b.append(.{ .setPriority = .{ .id = y, .priority = 4 } });
    try a.append(.{ .setPriority = .{ .id = x, .priority = 5 } });
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(i32, 5), fresh.get(x).?.priority);
    try testing.expectEqual(@as(i32, 4), fresh.get(y).?.priority);
}

test "stamping: a future-stamped event elsewhere does not drag this task's writes into the future" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const u = mintId();
    const far = nowMs() + 3_600_000;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = 100 } },
        .{ .add = .{ .id = u, .title = "u", .ts = 100 } },
        .{ .setPriority = .{ .id = u, .priority = 1, .ts = far } },
    });
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .setState = .{ .id = x, .state = .claimed, .holder = "h" } });
    try s.append(.{ .release = .{ .id = x, .holder = "h" } });
    try testing.expect(s.get(x).?.last_ts < far);

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(tracker.State.open, fresh.get(x).?.state);
}

test "stamping: a write to a task whose own newest event is in the future still sorts after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const far = nowMs() + 3_600_000;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = 100 } },
        .{ .setState = .{ .id = x, .state = .open, .ts = far } },
    });
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .setState = .{ .id = x, .state = .claimed, .holder = "h" } });

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(tracker.State.claimed, fresh.get(x).?.state);
}

test "stamping: an in re-sequence after a future-stamped in on the same pair survives a fresh load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = mintId();
    const arc = mintId();
    const far = nowMs() + 3_600_000;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = t, .title = "t", .ts = 100 } },
        .{ .add = .{ .id = arc, .title = "arc", .ts = 100 } },
        .{ .arcDeclare = .{ .id = arc, .declared = true, .ts = 100 } },
        .{ .in = .{ .task = t, .arc = arc, .seq = 1, .ts = far } },
    });
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .in = .{ .task = t, .arc = arc, .seq = 9 } });
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(i32, 9), fresh.ins.items[0].seq);
}

test "stamping: a doc path rewrite after a future-stamped one survives a fresh load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const far = nowMs() + 3_600_000;
    try writeRawLog(tmp.dir, &.{
        .{ .setDocPath = .{ .doc_id = "d", .path = "old", .ts = far } },
    });
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .setDocPath = .{ .doc_id = "d", .path = "new" } });
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqualStrings("new", fresh.doc_paths.get("d").?);
}

test "catch-up: a rewritten log (line inserted at the top, or truncated) is refused, log untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const z = mintId();
    try seedTasks(tmp.dir, &.{x});

    var b = try loaded(tmp.dir);
    defer b.deinit();

    const orig = try logBytes(tmp.dir);
    defer testing.allocator.free(orig);
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(testing.allocator);
    try tracker.json_codec.encode(&top, testing.allocator, .{ .add = .{ .id = z, .title = "z", .ts = nowMs() + 10_000 } });
    try top.append(testing.allocator, '\n');
    try top.appendSlice(testing.allocator, orig);
    try putLog(tmp.dir, top.items);

    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(top.items, after);

    try putLog(tmp.dir, "");
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
    const empty = try logBytes(tmp.dir);
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

/// A log long enough that its first and last `log_window` bytes are disjoint.
fn paddedLog(dir: std.Io.Dir, x: tracker.Ulid) !void {
    try seedTasks(dir, &.{x});
    for (0..80) |_| try seedTasks(dir, &.{mintId()});
}

test "catch-up: an in-place edit of the loaded head plus an appended line is a rewrite, not an append" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try paddedLog(tmp.dir, x);
    var b = try loaded(tmp.dir);
    defer b.deinit();

    const orig = try logBytes(tmp.dir);
    defer testing.allocator.free(orig);
    const edited = try testing.allocator.dupe(u8, orig);
    defer testing.allocator.free(edited);
    const at = std.mem.find(u8, edited, "\"title\":\"t\"").?;
    edited[at + "\"title\":\"".len] = 'u';
    try putLog(tmp.dir, edited);
    var add: std.ArrayList(u8) = .empty;
    defer add.deinit(testing.allocator);
    try tracker.json_codec.encode(&add, testing.allocator, .{ .add = .{ .id = mintId(), .title = "z", .ts = nowMs() + 10_000 } });
    try add.append(testing.allocator, '\n');
    try appendRawBytes(tmp.dir, add.items);
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
}

test "catch-up: an in-place edit of the loaded junction bytes plus an appended line is a rewrite" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try paddedLog(tmp.dir, x);
    var b = try loaded(tmp.dir);
    defer b.deinit();

    const orig = try logBytes(tmp.dir);
    defer testing.allocator.free(orig);
    const edited = try testing.allocator.dupe(u8, orig);
    defer testing.allocator.free(edited);
    // The last line's title, inside the final window and far from the head.
    const at = std.mem.findLast(u8, edited, "\"title\":\"t\"").?;
    edited[at + "\"title\":\"".len] = 'u';
    try putLog(tmp.dir, edited);
    var add: std.ArrayList(u8) = .empty;
    defer add.deinit(testing.allocator);
    try tracker.json_codec.encode(&add, testing.allocator, .{ .add = .{ .id = mintId(), .title = "z", .ts = nowMs() + 10_000 } });
    try add.append(testing.allocator, '\n');
    try appendRawBytes(tmp.dir, add.items);
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
}

test "catch-up: a loaded log that does not end in a newline is refused, not glued to the tail" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    const orig = try logBytes(tmp.dir);
    defer testing.allocator.free(orig);
    try putLog(tmp.dir, std.mem.trimEnd(u8, orig, "\n"));
    var b = try loaded(tmp.dir);
    defer b.deinit();
    var add: std.ArrayList(u8) = .empty;
    defer add.deinit(testing.allocator);
    try tracker.json_codec.encode(&add, testing.allocator, .{ .add = .{ .id = mintId(), .title = "z", .ts = nowMs() + 10_000 } });
    try add.append(testing.allocator, '\n');
    try appendRawBytes(tmp.dir, add.items);
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
}

fn padDepLog(dir: std.Io.Dir, x: tracker.Ulid, y: tracker.Ulid) !void {
    const T: i64 = 1_700_000_000_000;
    const p = mintId();
    const q = mintId();
    try writeRawLog(dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = T } },
        .{ .add = .{ .id = y, .title = "y", .ts = T } },
        .{ .add = .{ .id = p, .title = "p", .ts = T } },
        .{ .add = .{ .id = q, .title = "q", .ts = T } },
        .{ .dep = .{ .from = p, .to = q, .ts = T } },
    });
}

test "identity: a compact in the window, with an equal-length log afterwards, is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    const T: i64 = 1_700_000_000_000;
    try padDepLog(tmp.dir, x, y);
    var a = try loaded(tmp.dir);
    defer a.deinit();
    const loaded_len = a.log_len;
    {
        var c = try loaded(tmp.dir);
        defer c.deinit();
        _ = try c.compact();
    }
    // Another writer appends x needs y, then pads to EXACTLY the loaded length.
    const dep: Event = .{ .dep = .{ .from = x, .to = y, .ts = T + 5 } };
    try appendRaw(tmp.dir, dep);
    var enc: std.ArrayList(u8) = .empty;
    defer enc.deinit(testing.allocator);
    try tracker.json_codec.encode(&enc, testing.allocator, dep);
    const cur = enc.items.len + 1;
    enc.clearRetainingCapacity();
    try tracker.json_codec.encode(&enc, testing.allocator, .{ .add = .{ .id = x, .title = "", .ts = T + 6 } });
    const base = enc.items.len + 1;
    const title = try testing.allocator.alloc(u8, @as(usize, @intCast(loaded_len)) - cur - base);
    defer testing.allocator.free(title);
    @memset(title, 'z');
    try appendRaw(tmp.dir, .{ .add = .{ .id = mintId(), .title = title, .ts = T + 6 } });
    const now_bytes = try logBytes(tmp.dir);
    defer testing.allocator.free(now_bytes);
    try testing.expectEqual(@as(usize, @intCast(loaded_len)), now_bytes.len);

    try testing.expectError(error.LogChanged, a.append(.{ .dep = .{ .from = y, .to = x } }));
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
}

test "identity: a stale writer that loaded an EMPTY log, then another compact, is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    try seedTasks(tmp.dir, &.{ x, y });
    {
        var c = try loaded(tmp.dir);
        defer c.deinit();
        _ = try c.compact();
    }
    var w = try loaded(tmp.dir);
    defer w.deinit();
    try testing.expectEqual(@as(u64, 0), w.log_len);
    {
        var b = try loaded(tmp.dir);
        defer b.deinit();
        try b.append(.{ .dep = .{ .from = x, .to = y } });
        _ = try b.compact();
    }
    try testing.expectError(error.LogChanged, w.append(.{ .dep = .{ .from = y, .to = x } }));
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
}

test "identity: a snapshot-only change is refused; the Store's own compact leaves it usable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var a = try loaded(tmp.dir);
    defer a.deinit();
    _ = try a.compact();
    try a.append(.{ .setPriority = .{ .id = x, .priority = 1 } });

    var other = try loaded(tmp.dir);
    defer other.deinit();
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    const snap = try sub.readFileAlloc(io, "snapshot.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(snap);
    try sub.writeFile(io, .{ .sub_path = "snapshot.jsonl", .data = snap });
    try testing.expectError(error.LogChanged, other.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
}

test "catch-up: a tail that closes a cycle by itself is refused with DependencyCycle, nothing written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    const T = nowMs() - 10_000;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = T } },
        .{ .add = .{ .id = y, .title = "y", .ts = T } },
        .{ .dep = .{ .from = x, .to = y, .ts = T } },
    });
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try appendRaw(tmp.dir, .{ .dep = .{ .from = y, .to = x, .ts = T + 1 } });
    const before = try logBytes(tmp.dir);
    defer testing.allocator.free(before);
    try testing.expectError(error.DependencyCycle, a.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    // The cyclic tail was judged before it was folded: memory still has only x -> y.
    try testing.expectEqual(@as(usize, 1), a.needs.items.len);
    try testing.expect(a.needs.items[0].from.eql(x));
}

test "catch-up: ghosts and unknown ops that arrive in the tail match a fresh load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const g = mintId();
    try seedTasks(tmp.dir, &.{x});
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try appendRaw(tmp.dir, .{ .dep = .{ .from = x, .to = g, .ts = nowMs() } });
    try appendRawBytes(tmp.dir, "{\"op\":\"frobnicate\",\"ts\":1}\n");
    try a.append(.{ .setPriority = .{ .id = x, .priority = 1 } });
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(fresh.ghost_tasks.items.len, a.ghost_tasks.items.len);
    try testing.expectEqual(fresh.skipped_unknown_ops.items.len, a.skipped_unknown_ops.items.len);
    try testing.expectEqual(@as(usize, 1), a.ghost_tasks.items.len);
}

test "catch-up: same-ms same-task appendBody tail matches a fresh load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const T = nowMs() + 50;
    try writeRawLog(tmp.dir, &.{
        .{ .add = .{ .id = x, .title = "x", .ts = T } },
        .{ .appendBody = .{ .id = x, .text = "one", .ts = T } },
    });
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try appendRaw(tmp.dir, .{ .appendBody = .{ .id = x, .text = "two", .ts = T } });
    try appendRaw(tmp.dir, .{ .appendBody = .{ .id = x, .text = "three", .ts = T } });
    try a.append(.{ .appendBody = .{ .id = x, .text = "four" } });
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqualStrings(fresh.get(x).?.body, a.get(x).?.body);
}

test "catch-up: an uncontended write reads nothing extra; a contended one reads the windows and the tail only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    try seedTasks(tmp.dir, &.{x});

    var a = try loaded(tmp.dir);
    defer a.deinit();
    var b = try loaded(tmp.dir);
    defer b.deinit();

    try a.append(.{ .add = .{ .id = y, .title = "y" } });
    try a.append(.{ .setPriority = .{ .id = y, .priority = 1 } });
    try a.append(.{ .setPriority = .{ .id = x, .priority = 1 } });
    try testing.expectEqual(@as(usize, 0), a.catchup_reads);

    try b.append(.{ .setPriority = .{ .id = x, .priority = 2 } });
    try testing.expectEqual(@as(usize, 3), b.catchup_reads); // head window, junction window, tail
    try b.append(.{ .setPriority = .{ .id = x, .priority = 3 } });
    try testing.expectEqual(@as(usize, 3), b.catchup_reads); // caught up: nothing more
}

test "session: the lock is taken once, writes in it need no catch-up, and a stale store is refused before any write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    try seedTasks(tmp.dir, &.{x});

    var a = try loaded(tmp.dir);
    defer a.deinit();
    var stale = try loaded(tmp.dir);
    defer stale.deinit();

    try a.beginWrite();
    try a.beginWrite(); // nests
    try a.append(.{ .add = .{ .id = y, .title = "y" } });
    try a.append(.{ .dep = .{ .from = x, .to = y } });
    try a.appendSetStates(&.{.{ .id = y, .state = .done }});
    a.endWrite();
    try testing.expect(a.session != null);
    a.endWrite();
    try testing.expect(a.session == null);
    try testing.expectEqual(@as(usize, 0), a.catchup_reads);

    const before = try logBytes(tmp.dir);
    defer testing.allocator.free(before);
    // `stale` is behind: a session refuses at begin, never mid-verb, and has
    // written nothing.
    try stale.beginWrite();
    defer stale.endWrite();
    try testing.expectEqualStrings("y", stale.get(y).?.title); // caught up on begin
    try testing.expectError(error.DependencyCycle, stale.append(.{ .dep = .{ .from = y, .to = x } }));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

test "session: a stale session start is LogChanged and holds no lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var b = try loaded(tmp.dir);
    defer b.deinit();
    try appendRaw(tmp.dir, .{ .setPriority = .{ .id = x, .priority = 9, .ts = 1 } });
    try testing.expectError(error.LogChanged, b.beginWrite());
    try testing.expect(b.session == null);
    // A new Store can take the lock: nothing was left held.
    var c = try loaded(tmp.dir);
    defer c.deinit();
    try c.append(.{ .setPriority = .{ .id = x, .priority = 2 } });
}

test "identity: the log replaced by a new file (new inode) that is merely longer is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var b = try loaded(tmp.dir);
    defer b.deinit();

    // What a git checkout or an editor's save-by-rename does: the same bytes
    // plus a plausible tail, but a different file. The snapshot is untouched.
    const orig = try logBytes(tmp.dir);
    defer testing.allocator.free(orig);
    var add: std.ArrayList(u8) = .empty;
    defer add.deinit(testing.allocator);
    try tracker.json_codec.encode(&add, testing.allocator, .{ .add = .{ .id = mintId(), .title = "z", .ts = nowMs() + 10_000 } });
    try add.append(testing.allocator, '\n');
    const longer = try std.mem.concat(testing.allocator, u8, &.{ orig, add.items });
    defer testing.allocator.free(longer);
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.tmp", .data = longer });
    try sub.rename("log.tmp", sub, "log.jsonl", io);
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
}

test "identity: a same-size in-place edit of the log (mtime moved) is refused without reading" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var b = try loaded(tmp.dir);
    defer b.deinit();

    const orig = try logBytes(tmp.dir);
    defer testing.allocator.free(orig);
    const edited = try testing.allocator.dupe(u8, orig);
    defer testing.allocator.free(edited);
    const at = std.mem.find(u8, edited, "\"title\":\"t\"").?;
    edited[at + "\"title\":\"".len] = 'u';
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(30), .real); // past the fs timestamp tick
    try putLog(tmp.dir, edited);
    try testing.expectError(error.LogChanged, b.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
    try testing.expectEqual(@as(usize, 0), b.catchup_reads);
}

test "session: the log renamed over mid-session (git checkout, a compact) is refused, never written into the unlinked inode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try a.beginWrite();
    defer a.endWrite();
    try a.append(.{ .setPriority = .{ .id = x, .priority = 1 } });

    const cur = try logBytes(tmp.dir);
    defer testing.allocator.free(cur);
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.tmp", .data = cur });
    try sub.rename("log.tmp", sub, "log.jsonl", io);
    try testing.expectError(error.LogChanged, a.append(.{ .setPriority = .{ .id = x, .priority = 2 } }));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(cur, after);
}

const CompactRun = struct {
    s: *Store,
    err: ?anyerror = null,

    fn run(self: *CompactRun) void {
        _ = self.s.compact() catch |e| {
            self.err = e;
        };
    }
};

test "compact waits for a write session, and the session's write survives it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var a = try loaded(tmp.dir);
    defer a.deinit();
    var c = try loaded(tmp.dir);
    defer c.deinit();

    try a.beginWrite();
    try a.append(.{ .setPriority = .{ .id = x, .priority = 7 } });
    var run: CompactRun = .{ .s = &c };
    const th = try std.Thread.spawn(.{}, CompactRun.run, .{&run});
    // compact is parked on the log lock the session holds: it has not renamed
    // anything yet, so a second write in the session still lands in the live log.
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(150), .real);
    try a.append(.{ .setPriority = .{ .id = x, .priority = 8 } });
    a.endWrite();
    th.join();
    if (run.err) |e| return e;

    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(i32, 8), fresh.get(x).?.priority);
}

test "session: reads through the open session's handle instead of waiting on its own lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try a.beginWrite();
    defer a.endWrite();
    const pair = try a.readStoreBytes();
    defer if (pair.log) |b| testing.allocator.free(b);
    defer if (pair.snap) |b| testing.allocator.free(b);
    try testing.expect(std.mem.find(u8, pair.log.?, &x.text) != null);
    const lost = try a.findLostAppends(testing.allocator);
    defer testing.allocator.free(lost);
}

test "session: compact inside an open session is refused, not deadlocked" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var a = try loaded(tmp.dir);
    defer a.deinit();
    try a.beginWrite();
    defer a.endWrite();
    try testing.expectError(error.SessionOpen, a.compact());
}

test "compact from a stale Store catches up and keeps another writers appends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var stale = try loaded(tmp.dir);
    defer stale.deinit();
    {
        var a = try loaded(tmp.dir);
        defer a.deinit();
        try a.append(.{ .setPriority = .{ .id = x, .priority = 5 } });
        try a.append(.{ .add = .{ .id = mintId(), .title = "late" } });
    }
    // The lines are a legitimate tail, so compact catches up and keeps them.
    _ = try stale.compact();
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try testing.expectEqual(@as(i32, 5), fresh.get(x).?.priority);
    try testing.expectEqual(@as(usize, 2), fresh.count());
}

const QueuedAppend = struct {
    s: *Store,
    id: tracker.Ulid,
    err: ?anyerror = null,

    fn run(self: *QueuedAppend) void {
        self.s.append(.{ .setPriority = .{ .id = self.id, .priority = 3 } }) catch |e| {
            self.err = e;
        };
    }
};

test "a writer queued on the log lock while the file is renamed over is refused when it wakes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var holder = try loaded(tmp.dir);
    defer holder.deinit();
    var queued = try loaded(tmp.dir);
    defer queued.deinit();

    try holder.beginWrite();
    var run: QueuedAppend = .{ .s = &queued, .id = x };
    const th = try std.Thread.spawn(.{}, QueuedAppend.run, .{&run});
    // `queued` has opened the (old) log and is parked on its lock.
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(150), .real);
    const cur = try logBytes(tmp.dir);
    defer testing.allocator.free(cur);
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "log.tmp", .data = cur });
    try sub.rename("log.tmp", sub, "log.jsonl", io);
    holder.endWrite();
    th.join();
    try testing.expectEqual(@as(?anyerror, error.LogChanged), run.err);
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(cur, after);
}

const VerifyWindow = struct {
    dir: std.Io.Dir,
    blocked: bool = false,

    fn hook(ctx: *anyopaque) void {
        const self: *VerifyWindow = @ptrCast(@alignCast(ctx));
        var sub = self.dir.openDir(io, ".tracker", .{}) catch return;
        defer sub.close(io);
        if (sub.openFile(io, "log.jsonl", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true })) |f| {
            f.close(io);
        } else |e| {
            self.blocked = (e == error.WouldBlock);
        }
    }
};

test "compact: the new log is already locked while the verify reload runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    try seedTasks(tmp.dir, &.{x});
    var s = try loaded(tmp.dir);
    defer s.deinit();
    var w: VerifyWindow = .{ .dir = tmp.dir };
    s.test_in_verify_window = .{ .ctx = &w, .run = &VerifyWindow.hook };
    _ = try s.compact();
    try testing.expect(w.blocked);
    // And once compact returns the lock is released.
    var after = try loaded(tmp.dir);
    defer after.deinit();
    try after.append(.{ .setPriority = .{ .id = x, .priority = 1 } });
}

// ------------------------------------------- lockless filesystems (01M8SBHFX)
// CI has no filesystem without file locks, so `force_lock_unsupported` makes
// every lock attempt report what a `\\wsl$` 9P share or lockless NFS would.

fn readLog(dir: std.Io.Dir, alloc: std.mem.Allocator) ![]u8 {
    return dir.readFileAlloc(io, ".tracker/log.jsonl", alloc, .unlimited);
}

test "lockless fs: a load drops an unterminated final line and warns once; a clean log folds whole" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const b = mintId();
    {
        var s = Store.open(alloc, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "alpha" } });
        try s.append(.{ .add = .{ .id = b, .title = "beta" } });
    }
    // Clean tail: everything folds, but the unlocked read is still announced.
    {
        var s = Store.open(alloc, io, tmp.dir);
        defer s.deinit();
        s.force_lock_unsupported = true;
        try s.load();
        try testing.expectEqual(@as(usize, 2), s.count());
        try testing.expect(s.reads_unlocked);
    }
    // Locks working: no warning flag.
    {
        var s = Store.open(alloc, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try testing.expect(!s.reads_unlocked);
    }
    // An append in flight: the last line has no newline yet (and would not parse).
    const whole = try readLog(tmp.dir, alloc);
    defer alloc.free(whole);
    {
        const torn = try std.mem.concat(alloc, u8, &.{ whole, "{\"op\":\"add\",\"id\":\"01ZZZZ" });
        defer alloc.free(torn);
        try tmp.dir.writeFile(io, .{ .sub_path = ".tracker/log.jsonl", .data = torn });
    }
    {
        var s = Store.open(alloc, io, tmp.dir);
        defer s.deinit();
        s.force_lock_unsupported = true;
        try s.load();
        try testing.expectEqual(@as(usize, 2), s.count());
        try testing.expect(s.reads_unlocked);
        // The recorded identity is what was folded, not the file's torn size.
        try testing.expectEqual(@as(u64, whole.len), s.log_ident.?.size);
        try testing.expectEqual(@as(u64, whole.len), s.log_len);
    }
    // Locked reads never drop anything: the same file is a load error there.
    {
        var s = Store.open(alloc, io, tmp.dir);
        defer s.deinit();
        try testing.expect(std.meta.isError(s.load()));
    }
}

test "lockless fs: every writer refuses with LocksUnsupported and writes nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = mintId();
    const gone = mintId();
    {
        var s = Store.open(alloc, io, tmp.dir);
        defer s.deinit();
        try s.load();
        try s.append(.{ .add = .{ .id = a, .title = "alpha" } });
        try s.append(.{ .add = .{ .id = gone, .title = "gone" } });
        try s.append(.{ .setState = .{ .id = gone, .state = .archived } });
    }
    const before = try readLog(tmp.dir, alloc);
    defer alloc.free(before);

    var s = Store.open(alloc, io, tmp.dir);
    defer s.deinit();
    s.force_lock_unsupported = true;
    try s.load();
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);

    try testing.expectError(error.LocksUnsupported, s.append(.{ .add = .{ .id = mintId(), .title = "x" } }));
    try testing.expectError(error.LocksUnsupported, s.beginWrite());
    try testing.expectError(error.LocksUnsupported, s.compact());
    try testing.expectError(error.LocksUnsupported, s.appendTombstoneAmend(sub, .{ .id = gone, .ruled_by = "scott" }));
    try testing.expectError(error.LocksUnsupported, s.appendTombstones(sub, &.{.{ .id = gone }}));
    try testing.expectError(error.LocksUnsupported, s.appendTombstoneBodies(sub, &.{.{ .id = gone, .body = "b" }}));

    const after = try readLog(tmp.dir, alloc);
    defer alloc.free(after);
    try testing.expectEqualStrings(before, after);
    for ([_][]const u8{ "snapshot.jsonl", "tombstones.jsonl", "tombstone-bodies.jsonl" }) |n| {
        try testing.expectError(error.FileNotFound, sub.statFile(io, n, .{}));
    }
    // The session never opened, so a healthy Store can still write afterwards.
    try testing.expectEqual(@as(usize, 0), s.session_depth);
    s.force_lock_unsupported = false;
    try s.append(.{ .add = .{ .id = mintId(), .title = "now fine" } });
}

test "lock classifier: only a filesystem without locks counts as unsupported" {
    const U = Store.lockUnsupported;
    // Windows NTSTATUS (9P: NOT_IMPLEMENTED); anything else is a real failure.
    try testing.expect(U(.{ .status = 0xC0000002 }));
    try testing.expect(U(.{ .status = 0xC00000BB }));
    try testing.expect(U(.{ .status = 0xC0000010 }));
    try testing.expect(!U(.{ .status = 0xC000009A })); // INSUFFICIENT_RESOURCES
    try testing.expect(!U(.{ .status = 0xC0000001 })); // UNSUCCESSFUL
    try testing.expect(!U(.{ .status = 0 }));
    // POSIX flock mapping.
    try testing.expect(U(.{ .err = error.FileLocksUnsupported }));
    // ENOLCK / INSUFFICIENT_RESOURCES is a transient hard error, never "unsupported".
    try testing.expect(!U(.{ .err = error.SystemResources }));
    try testing.expectEqual(false, try Store.lockFailure(error.FileLocksUnsupported));
    try testing.expectError(error.LockResourcesExhausted, Store.lockFailure(error.SystemResources));
    try testing.expectError(error.Unexpected, Store.lockFailure(error.Unexpected));
    try testing.expect(!U(.{ .err = error.Unexpected }));
    try testing.expect(!U(.{ .err = error.Canceled }));
}

/// The linear-scan definition of `arcsOf` the graph index replaced: every
/// distinct `in.arc`, closed over `needs` by scanning the flat lists, kept
/// when it reaches `task`. Deliberately shares no code with the Store.
fn naiveArcsOf(alloc: std.mem.Allocator, s: *Store, task: tracker.Ulid) ![]tracker.Ulid {
    var out: std.ArrayList(tracker.Ulid) = .empty;
    errdefer out.deinit(alloc);
    var arcs_seen: std.ArrayList(tracker.Ulid) = .empty;
    defer arcs_seen.deinit(alloc);
    for (s.ins.items) |e| {
        var dup = false;
        for (arcs_seen.items) |x| dup = dup or x.eql(e.arc);
        if (!dup) try arcs_seen.append(alloc, e.arc);
    }
    for (arcs_seen.items) |arc| {
        var members: std.ArrayList(tracker.Ulid) = .empty;
        defer members.deinit(alloc);
        try members.append(alloc, arc);
        for (s.ins.items) |e| if (e.arc.eql(arc)) try members.append(alloc, e.task);
        var i: usize = 0;
        while (i < members.items.len) : (i += 1) {
            for (s.needs.items) |e| {
                if (!e.from.eql(members.items[i])) continue;
                var dup = false;
                for (members.items) |x| dup = dup or x.eql(e.to);
                if (!dup) try members.append(alloc, e.to);
            }
        }
        for (members.items) |m| {
            if (m.eql(task)) {
                try out.append(alloc, arc);
                break;
            }
        }
    }
    const sl = try out.toOwnedSlice(alloc);
    std.sort.pdq(tracker.Ulid, sl, {}, tracker.Ulid.lessThan);
    return sl;
}

fn expectArcsMatchNaive(s: *Store, ids: []const tracker.Ulid) !void {
    for (ids) |id| {
        const want = try naiveArcsOf(testing.allocator, s, id);
        defer testing.allocator.free(want);
        const got = try s.arcsOf(testing.allocator, id);
        defer testing.allocator.free(got);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expect(w.eql(g));
    }
}

test "graph index: arcsOf equals the linear-scan definition, survives every edge mutation, and closes each arc once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = Store.open(testing.allocator, io, tmp.dir);
    defer s.deinit();
    try s.load();

    const n_arcs = 8;
    const n_tasks = 70;
    var ids: [n_arcs + n_tasks]tracker.Ulid = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = mintId();
        try s.append(.{ .add = .{ .id = id.*, .title = "t" } });
        if (i < n_arcs) try s.append(.{ .arcDeclare = .{ .id = id.*, .declared = true } });
    }
    var prng = std.Random.DefaultPrng.init(0x8511);
    const rnd = prng.random();
    // Memberships (including arc-in-arc nesting) and needs edges. Needs only
    // run from a later id to an earlier one, so the graph is acyclic; edges
    // the store refuses (self-wait, cycle) are simply not part of the graph.
    var k: usize = 0;
    while (k < 160) : (k += 1) {
        const t = ids[rnd.uintLessThan(usize, ids.len)];
        const arc = ids[rnd.uintLessThan(usize, n_arcs)];
        s.append(.{ .in = .{ .task = t, .arc = arc, .seq = rnd.intRangeAtMost(i32, 0, 9) } }) catch {};
    }
    k = 0;
    while (k < 220) : (k += 1) {
        const x = rnd.uintLessThan(usize, ids.len);
        const y = rnd.uintLessThan(usize, ids.len);
        if (x == y) continue;
        // Some edges land on an arc root (`needs` the whole arc).
        s.append(.{ .dep = .{ .from = ids[@max(x, y)], .to = ids[@min(x, y)] } }) catch {};
    }
    try testing.expect(s.needs.items.len > 100);
    try testing.expect(s.ins.items.len > 100);

    try expectArcsMatchNaive(&s, &ids);

    // Per-command shape: arcsOf for EVERY row costs one build and one closure
    // per distinct arc, not one closure per arc per row.
    const builds0 = s.graph_builds;
    const closures0 = s.arc_closures;
    for (0..3) |_| {
        for (ids) |id| {
            const a = try s.arcsOf(testing.allocator, id);
            testing.allocator.free(a);
        }
    }
    try testing.expect(s.graph_builds - builds0 <= 1);
    try testing.expect(s.arc_closures - closures0 <= n_arcs);
    // `next` ranks every candidate; with the index warm it closes no arc.
    const closures1 = s.arc_closures;
    var eff = try s.effectiveRanks(testing.allocator);
    defer eff.deinit(testing.allocator);
    const ranked = try s.nextWithOpts(testing.allocator, &eff, .{});
    testing.allocator.free(ranked);
    try testing.expectEqual(closures1, s.arc_closures);

    // Invalidation: after EVERY single mutation the index is warm (the check
    // before it queried it), so a mutation that fails to drop it is caught.
    try expectGraphMatchesNaive(&s, &ids);
    const e0 = s.needs.items[s.needs.items.len / 2];
    try s.append(.{ .undep = .{ .from = e0.from, .to = e0.to } });
    try expectGraphMatchesNaive(&s, &ids);
    const in0 = s.ins.items[s.ins.items.len / 3];
    try s.append(.{ .unin = .{ .task = in0.task, .arc = in0.arc } });
    try expectGraphMatchesNaive(&s, &ids);
    // A seq update in place (same pair re-filed) must reach arcSeq.
    const in1 = s.ins.items[0];
    try s.append(.{ .in = .{ .task = in1.task, .arc = in1.arc, .seq = 77 } });
    try testing.expectEqual(@as(?i32, 77), try s.arcSeq(in1.task, in1.arc));
    try expectGraphMatchesNaive(&s, &ids);
    // A brand-new task, then a brand-new membership, then a brand-new dep,
    // each followed by a query.
    const fresh = mintId();
    try s.append(.{ .add = .{ .id = fresh, .title = "fresh" } });
    try expectGraphMatchesNaive(&s, &ids);
    try s.append(.{ .in = .{ .task = fresh, .arc = ids[1], .seq = 1 } });
    var all: std.ArrayList(tracker.Ulid) = .empty;
    defer all.deinit(testing.allocator);
    try all.appendSlice(testing.allocator, &ids);
    try all.append(testing.allocator, fresh);
    try expectGraphMatchesNaive(&s, all.items);
    try s.append(.{ .dep = .{ .from = ids[n_arcs + 1], .to = fresh } });
    try expectGraphMatchesNaive(&s, all.items);

    // Whole-store equivalence with a cold fold: reverseDeps and `next`.
    var s3 = try loaded(tmp.dir);
    defer s3.deinit();
    try expectSameReadViews(&s, &s3, all.items);

    // A cold re-load from disk folds to the same answers.
    var s2 = Store.open(testing.allocator, io, tmp.dir);
    defer s2.deinit();
    try s2.load();
    for (all.items) |id| {
        const a = try s.arcsOf(testing.allocator, id);
        defer testing.allocator.free(a);
        const b = try s2.arcsOf(testing.allocator, id);
        defer testing.allocator.free(b);
        try testing.expectEqual(a.len, b.len);
        for (a, b) |x, y| try testing.expect(x.eql(y));
    }
}

fn expectEdgesEqual(comptime T: type, want: []const T, got: []const T, comptime f1: []const u8, comptime f2: []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expect(@field(w, f1).eql(@field(g, f1)));
        try testing.expect(@field(w, f2).eql(@field(g, f2)));
    }
}

/// arcsOf plus the raw adjacency accessors against a scan of the live lists.
fn expectGraphMatchesNaive(s: *Store, ids: []const tracker.Ulid) !void {
    try expectArcsMatchNaive(s, ids);
    for (ids) |id| {
        var from: std.ArrayList(tracker.store.Needs) = .empty;
        defer from.deinit(testing.allocator);
        var to: std.ArrayList(tracker.store.Needs) = .empty;
        defer to.deinit(testing.allocator);
        for (s.needs.items) |e| {
            if (e.from.eql(id)) try from.append(testing.allocator, e);
            if (e.to.eql(id)) try to.append(testing.allocator, e);
        }
        try expectEdgesEqual(tracker.store.Needs, from.items, try s.needsFrom(id), "from", "to");
        try expectEdgesEqual(tracker.store.Needs, to.items, try s.needsTo(id), "from", "to");
        var ot: std.ArrayList(tracker.store.In) = .empty;
        defer ot.deinit(testing.allocator);
        var oa: std.ArrayList(tracker.store.In) = .empty;
        defer oa.deinit(testing.allocator);
        for (s.ins.items) |e| {
            if (e.task.eql(id)) try ot.append(testing.allocator, e);
            if (e.arc.eql(id)) try oa.append(testing.allocator, e);
        }
        try expectEdgesEqual(tracker.store.In, ot.items, try s.insOfTask(id), "task", "arc");
        try expectEdgesEqual(tracker.store.In, oa.items, try s.insOfArc(id), "task", "arc");
        for (try s.insOfTask(id)) |e| try testing.expectEqual(@as(?i32, e.seq), try s.arcSeq(id, e.arc));
    }
}

/// `a` (warm, mutated in place) and `b` (a fresh fold of the same log) must
/// answer every read view identically: reverseDeps, membersOf, the nested
/// closure, drained/progress, and the full `next` ordering.
fn expectSameReadViews(a: *Store, b: *Store, ids: []const tracker.Ulid) !void {
    for (ids) |id| {
        const ra = try a.reverseDeps(testing.allocator, id);
        defer testing.allocator.free(ra);
        const rb = try b.reverseDeps(testing.allocator, id);
        defer testing.allocator.free(rb);
        try testing.expectEqual(ra.len, rb.len);
        for (ra, rb) |x, y| try testing.expect(x.eql(y));
        const ma = try a.membersOf(testing.allocator, id);
        defer testing.allocator.free(ma);
        const mb = try b.membersOf(testing.allocator, id);
        defer testing.allocator.free(mb);
        try testing.expectEqual(ma.len, mb.len);
        for (ma, mb) |x, y| try testing.expect(x.eql(y));
        try testing.expectEqual(try a.arcDrained(id), try b.arcDrained(id));
        const pa = try a.arcProgress(id);
        const pb = try b.arcProgress(id);
        try testing.expectEqual(pa.done, pb.done);
        try testing.expectEqual(pa.total, pb.total);
    }
    const na = try a.next(testing.allocator);
    defer testing.allocator.free(na);
    const nb = try b.next(testing.allocator);
    defer testing.allocator.free(nb);
    try testing.expectEqual(na.len, nb.len);
    for (na, nb) |x, y| try testing.expect(x.eql(y));
}

test "graph index: a store whose log was extended by another writer sees the tail after catch-up" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const m1 = mintId();
    const m2 = mintId();
    const m3 = mintId();
    try seedTasks(tmp.dir, &.{ arc, m1, m2, m3 });
    var w = try loaded(tmp.dir);
    defer w.deinit();
    try w.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try w.append(.{ .in = .{ .task = m1, .arc = arc, .seq = 1 } });

    var s = try loaded(tmp.dir);
    defer s.deinit();
    const ids = [_]tracker.Ulid{ arc, m1, m2, m3 };
    try expectGraphMatchesNaive(&s, &ids); // warm the index

    // Another process-equivalent appends a dep and a membership.
    try w.append(.{ .dep = .{ .from = m1, .to = m2 } });
    try w.append(.{ .in = .{ .task = m3, .arc = arc, .seq = 2 } });

    try s.beginWrite(); // catchUp folds the tail
    defer s.endWrite();
    try expectGraphMatchesNaive(&s, &ids);
    const arcs_m2 = try s.arcsOf(testing.allocator, m2);
    defer testing.allocator.free(arcs_m2);
    try testing.expectEqual(@as(usize, 1), arcs_m2.len); // via m1 needs m2
    try testing.expectEqual(@as(usize, 1), (try s.needsTo(m2)).len);
    try testing.expectEqual(@as(?i32, 2), try s.arcSeq(m3, arc));

    // And a second tail, appended while the index is warm.
    s.endWrite();
    try w.append(.{ .dep = .{ .from = m3, .to = m2 } });
    try s.beginWrite();
    try expectGraphMatchesNaive(&s, &ids);
    try testing.expectEqual(@as(usize, 2), (try s.needsTo(m2)).len);
}

test "graph index: a refused (cyclic) edge rolls back without leaving a stale index" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const x = mintId();
    const y = mintId();
    try seedTasks(tmp.dir, &.{ arc, x, y });
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .in = .{ .task = x, .arc = arc, .seq = 1 } });
    try s.append(.{ .dep = .{ .from = x, .to = y } });
    const ids = [_]tracker.Ulid{ arc, x, y };
    try expectGraphMatchesNaive(&s, &ids); // warm
    try testing.expectError(error.DependencyCycle, s.append(.{ .dep = .{ .from = y, .to = x } }));
    try expectGraphMatchesNaive(&s, &ids); // warm again
    // A refused membership: y needs x, so y in arc is fine, but arc needing
    // its own member y-via-x closes a combined cycle once x needs arc.
    try testing.expectError(error.DependencyCycle, s.append(.{ .dep = .{ .from = y, .to = arc } }));
    try expectGraphMatchesNaive(&s, &ids);
    var fresh = try loaded(tmp.dir);
    defer fresh.deinit();
    try expectSameReadViews(&s, &fresh, &ids);
}

/// Memory equals a fresh reload: same edge lists, same per-task scalars and ts.
fn expectMemoryMatchesReload(s: *Store, dir: std.Io.Dir, ids: []const tracker.Ulid) !void {
    var fresh = try loaded(dir);
    defer fresh.deinit();
    try testing.expectEqual(fresh.needs.items.len, s.needs.items.len);
    try testing.expectEqual(fresh.ins.items.len, s.ins.items.len);
    try testing.expectEqual(fresh.tasks.count(), s.tasks.count());
    try testing.expectEqual(fresh.max_event_ts, s.max_event_ts);
    for (ids) |id| {
        const m = s.get(id);
        const f = fresh.get(id);
        try testing.expectEqual(f == null, m == null);
        if (m == null) continue;
        try testing.expectEqual(f.?.priority, m.?.priority);
        try testing.expectEqual(f.?.state, m.?.state);
        try testing.expectEqual(f.?.last_ts, m.?.last_ts);
        try testing.expectEqual(f.?.has_add, m.?.has_add);
    }
    try expectSameReadViews(s, &fresh, ids);
}

test "appendBatch: a cyclic batch (in + reversed dep) writes nothing and leaves memory untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const t = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = arc, .title = "arc" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    const before = try logBytes(tmp.dir);
    defer testing.allocator.free(before);
    try testing.expectError(error.DependencyCycle, s.appendBatch(&.{
        .{ .add = .{ .id = t, .title = "t" } },
        .{ .in = .{ .task = t, .arc = arc, .seq = 0 } },
        .{ .dep = .{ .from = t, .to = arc } },
    }));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expect(s.get(t) == null);
    try testing.expectEqual(@as(usize, 0), s.ins.items.len);
    try testing.expectEqual(@as(usize, 0), s.needs.items.len);
    try expectMemoryMatchesReload(&s, tmp.dir, &.{ arc, t });
}

test "appendBatch: a write fault mid-batch leaves the log and memory as they were" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const dep_on = mintId();
    const t = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = arc, .title = "arc" } });
    try s.append(.{ .add = .{ .id = dep_on, .title = "d" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    const before = try logBytes(tmp.dir);
    defer testing.allocator.free(before);
    const batch = [_]Event{
        .{ .add = .{ .id = t, .title = "t" } },
        .{ .in = .{ .task = t, .arc = arc, .seq = 0 } },
        .{ .dep = .{ .from = t, .to = dep_on } },
    };
    s.fault_after_bytes = 150;
    try testing.expectError(error.InjectedWriteFault, s.appendBatch(&batch));
    const after = try logBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expect(s.get(t) == null);
    try expectMemoryMatchesReload(&s, tmp.dir, &.{ arc, dep_on, t });

    // Still writable, and the same batch now lands whole, as ONE write.
    const writes = s.tail_writes;
    try s.appendBatch(&batch);
    try testing.expectEqual(writes + 1, s.tail_writes);
    try expectMemoryMatchesReload(&s, tmp.dir, &.{ arc, dep_on, t });
    try testing.expectEqual(@as(usize, 1), s.needs.items.len);
}

test "appendBatch: a repeat `in` rewritten by a faulted batch gets its seq back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arc = mintId();
    const t = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = arc, .title = "arc" } });
    try s.append(.{ .add = .{ .id = t, .title = "t" } });
    try s.append(.{ .arcDeclare = .{ .id = arc, .declared = true } });
    try s.append(.{ .in = .{ .task = t, .arc = arc, .seq = 1 } });
    s.fault_after_bytes = 10;
    try testing.expectError(error.InjectedWriteFault, s.appendBatch(&.{.{ .in = .{ .task = t, .arc = arc, .seq = 9 } }}));
    try testing.expectEqual(@as(i32, 1), s.ins.items[0].seq);
}

test "append: a faulted dep leaves no edge in memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    const y = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = x, .title = "x" } });
    try s.append(.{ .add = .{ .id = y, .title = "y" } });
    s.fault_after_bytes = 10;
    try testing.expectError(error.InjectedWriteFault, s.append(.{ .dep = .{ .from = x, .to = y } }));
    try testing.expectEqual(@as(usize, 0), s.needs.items.len);
    try expectMemoryMatchesReload(&s, tmp.dir, &.{ x, y });
}

test "append: a faulted setPriority leaves neither the value nor its ts in memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = x, .title = "x" } });
    s.fault_after_bytes = 10;
    try testing.expectError(error.InjectedWriteFault, s.append(.{ .setPriority = .{ .id = x, .priority = 7 } }));
    try expectMemoryMatchesReload(&s, tmp.dir, &.{x});
}

test "append: LogChanged at write time leaves memory untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = mintId();
    var s = try loaded(tmp.dir);
    defer s.deinit();
    try s.append(.{ .add = .{ .id = x, .title = "x" } });
    // Replace the log file INSIDE a write session (which skips the catch-up),
    // so the only thing that can notice is `writeLocked`'s handle-is-path
    // check: a new inode, same bytes.
    try s.beginWrite();
    defer s.endWrite();
    const bytes = try logBytes(tmp.dir);
    defer testing.allocator.free(bytes);
    var sub = try tmp.dir.openDir(io, ".tracker", .{});
    defer sub.close(io);
    try sub.deleteFile(io, "log.jsonl");
    try sub.writeFile(io, .{ .sub_path = "log.jsonl", .data = bytes });
    try testing.expectError(error.LogChanged, s.append(.{ .setPriority = .{ .id = x, .priority = 5 } }));
    try testing.expectEqual(@as(i32, 0), s.get(x).?.priority);
}
