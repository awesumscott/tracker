// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Live refresh: poll the identity of `.tracker/log.jsonl` and
//! `.tracker/snapshot.jsonl` from the run loop's tick and call a refresh
//! callback when either changed (or appeared/disappeared). Identity is
//! inode + size + mtime, the same triple the store's catch-up compares
//! (`Store.FileIdent`); std-only, so it builds for Windows too.
//!
//! The poll is throttled to `interval_us` regardless of how often the loop
//! ticks (terminal: every key and ~100 ms idle; native: a 50 ms timer). The
//! identity is stat'ed BEFORE the refresh and committed only when the refresh
//! succeeded: a write landing mid-refresh leaves the stored identity older
//! than the data, so the next poll sees the change again and converges (the
//! unlocked-read case: a torn tail is dropped by the store, and the finished
//! append changes the size); a failed refresh is retried, not remembered.

const std = @import("std");
const Io = std.Io;
const prism = @import("prism");
const data = @import("data.zig");

/// The files that make up the store's state, relative to the store root.
pub const watched = [_][]const u8{ ".tracker/log.jsonl", ".tracker/snapshot.jsonl" };

pub const Ident = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: i96,

    fn of(st: Io.File.Stat) Ident {
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds };
    }
};

/// Both files' identities; null = absent (or unstat-able).
pub const Snapshot = [watched.len]?Ident;

pub fn eql(a: Snapshot, b: Snapshot) bool {
    for (a, b) |x, y| {
        if (x == null or y == null) {
            if (x != null or y != null) return false;
            continue;
        }
        if (x.?.inode != y.?.inode or x.?.size != y.?.size or x.?.mtime != y.?.mtime) return false;
    }
    return true;
}

pub const Watcher = struct {
    store: *const data.Data,
    ctx: ?*anyopaque,
    refresh_fn: *const fn (ctx: ?*anyopaque) anyerror!void,
    interval_us: u64 = 750_000,
    /// What the visible rows were last built from.
    seen: Snapshot,
    last_poll_us: ?u64 = null,
    /// Refreshes fired (tests count these: no change must mean none).
    refreshes: usize = 0,

    /// Baseline = the current identity: the view was just built from it.
    pub fn init(store: *const data.Data, ctx: ?*anyopaque, refresh_fn: *const fn (?*anyopaque) anyerror!void) Watcher {
        return .{ .store = store, .ctx = ctx, .refresh_fn = refresh_fn, .seen = identify(store) };
    }

    pub fn identify(store: *const data.Data) Snapshot {
        var s: Snapshot = undefined;
        for (watched, 0..) |p, i| {
            s[i] = if (store.dir.statFile(store.io, p, .{})) |st| Ident.of(st) else |_| null;
        }
        return s;
    }

    /// Poll if `interval_us` has passed since the last poll. Returns whether a
    /// refresh succeeded. A refresh error is swallowed (retried next poll),
    /// like the view's own handlers do.
    pub fn poll(self: *Watcher, now_us: u64) bool {
        if (self.last_poll_us) |last| {
            if (now_us -| last < self.interval_us) return false;
        }
        self.last_poll_us = now_us;
        const cur = identify(self.store);
        if (eql(cur, self.seen)) return false;
        self.refreshes += 1;
        self.refresh_fn(self.ctx) catch return false; // keep `seen`: try again
        self.seen = cur;
        return true;
    }

    /// prism's `on_tick` hook (`tick_ctx` = *Watcher).
    pub fn onTick(ctx: ?*anyopaque, tick: prism.Tick) void {
        const self: *Watcher = @ptrCast(@alignCast(ctx.?));
        _ = self.poll(@intFromEnum(tick.now));
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const list_view = @import("list_view.zig");

fn viewRefresh(ctx: ?*anyopaque) anyerror!void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    return v.refresh();
}

const new_line =
    \\{"op":"add","id":"01AAAAAAF0000000000000000F","title":"Late arrival","short":"01AAAAAAF","ts":2000}
    \\
;

test "an appended line shows up and the selection is kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, v, viewRefresh);
    const rows = v.rowCount();

    // Move the cursor off row 0 so "kept" means something.
    v.table.setRowCursor(.at(1));
    const keep = try testing.allocator.dupe(u8, v.selectedId().?);
    defer testing.allocator.free(keep);

    try testing.expect(!w.poll(1_000_000)); // nothing changed
    try testing.expectEqual(@as(usize, 0), w.refreshes);

    const grown = try std.mem.concat(testing.allocator, u8, &.{ data.fixture_log, new_line });
    defer testing.allocator.free(grown);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = grown });

    try testing.expect(w.poll(2_000_000));
    try testing.expectEqual(@as(usize, 1), w.refreshes);
    try testing.expectEqual(rows + 1, v.rowCount());
    try testing.expectEqualStrings(keep, v.selectedId().?);

    try testing.expect(!w.poll(3_000_000)); // settled: no re-dispatch
    try testing.expectEqual(@as(usize, 1), w.refreshes);
}

test "a snapshot appearing, changing and vanishing is detected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, v, viewRefresh);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/snapshot.jsonl", .data = "" });
    try testing.expect(w.poll(1_000_000)); // appeared (compact's first snapshot)
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/snapshot.jsonl", .data = "\n" });
    try testing.expect(w.poll(2_000_000)); // replaced
    try tmp.dir.deleteFile(testing.io, ".tracker/snapshot.jsonl");
    try testing.expect(w.poll(3_000_000)); // vanished
    try testing.expect(!w.poll(4_000_000));
    try testing.expectEqual(@as(usize, 3), w.refreshes);
}

test "the poll interval is respected against an injected clock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, v, viewRefresh);
    w.interval_us = 500_000;

    try testing.expect(!w.poll(10_000_000)); // first poll: baseline unchanged
    const grown = try std.mem.concat(testing.allocator, u8, &.{ data.fixture_log, new_line });
    defer testing.allocator.free(grown);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = grown });

    try testing.expect(!w.poll(10_100_000)); // too soon: change not looked at
    try testing.expect(!w.poll(10_499_999));
    try testing.expectEqual(@as(usize, 0), w.refreshes);
    try testing.expect(w.poll(10_500_000));
    try testing.expectEqual(@as(usize, 1), w.refreshes);
}

var fail_once: bool = true;
fn flaky(ctx: ?*anyopaque) anyerror!void {
    if (fail_once) {
        fail_once = false;
        return error.OutOfMemory;
    }
    return viewRefresh(ctx);
}

test "a failed refresh is retried on the next poll, not remembered as done" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    fail_once = true;
    var w = Watcher.init(&store, v, flaky);
    const rows = v.rowCount();
    const grown = try std.mem.concat(testing.allocator, u8, &.{ data.fixture_log, new_line });
    defer testing.allocator.free(grown);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = grown });

    try testing.expect(!w.poll(1_000_000)); // refresh failed
    try testing.expectEqual(rows, v.rowCount());
    try testing.expect(w.poll(2_000_000)); // retried
    try testing.expectEqual(rows + 1, v.rowCount());
}
