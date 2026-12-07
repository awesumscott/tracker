// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Live refresh: poll the identity of the store's files from the run loop's
//! tick and call a refresh callback when any changed (or appeared/disappeared).
//! Identity is inode + size + mtime, the same triple the store's catch-up
//! compares (`Store.FileIdent`); std-only, so it builds for Windows too.
//!
//! Cost control. A refresh is a full re-load (seconds on a big store), so the
//! next poll is scheduled `max(interval, 3 x took)` after the refresh ENDS,
//! capped at `max_wait_us` (UI duty at most ~25%). While the user is typing
//! (input < `idle_us` ago) a pending change is deferred, unless the view has
//! been stale for `stale_us`.
//!
//! Correctness. Identity is stat'ed BEFORE the refresh and committed only when
//! it succeeded: a write landing mid-refresh leaves the stored identity older
//! than the data, so the next poll sees it again and converges (the
//! unlocked-read torn-tail case). A failed refresh backs off exponentially and
//! says so on the status bar. Only FileNotFound means "absent"; any other
//! stat error skips the poll and keeps what was seen.

const std = @import("std");
const Io = std.Io;
const prism = @import("prism");
const store_mod = @import("tracker").store;
const data = @import("data.zig");

/// The files whose change can alter what a query shows, relative to the store root, named by the
/// store's own constants. The config is one: fixing a malformed `config.json` clears its warning.
pub const watched = [_][]const u8{
    store_mod.tracker_subdir ++ "/" ++ store_mod.log_name,
    store_mod.tracker_subdir ++ "/" ++ store_mod.snapshot_name,
    store_mod.tracker_subdir ++ "/" ++ store_mod.tombstones_name,
    store_mod.tracker_subdir ++ "/" ++ store_mod.config_name,
};

pub const Ident = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: i96,

    fn of(st: Io.File.Stat) Ident {
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds };
    }
};

/// Every watched file's identity; null = absent.
pub const Snapshot = [watched.len]?Ident;

pub const absent: Snapshot = @splat(null);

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

pub const Hooks = struct {
    ctx: ?*anyopaque,
    /// `live`: the store changed (vs a refresh the user asked for).
    refresh: *const fn (ctx: ?*anyopaque, live: bool) anyerror!void,
    /// Report a live-refresh failure; null = silent.
    note: ?*const fn (ctx: ?*anyopaque, msg: []const u8) void = null,
};

pub const Watcher = struct {
    store: *const data.Data,
    hooks: Hooks,
    interval_us: u64 = 750_000,
    max_wait_us: u64 = 10_000_000,
    idle_us: u64 = 1_000_000,
    stale_us: u64 = 5_000_000,
    max_backoff_us: u64 = 30_000_000,
    /// A text edit re-queries once typing pauses this long.
    debounce_us: u64 = 300_000,
    /// Injectable clock (tests); default reads the monotonic clock via the store's `Io`.
    clock: *const fn (*const Watcher) prism.Instant = realClock,
    /// What the visible rows were last built from. Taken by `init`.
    seen: Snapshot,
    last_poll: ?prism.Instant = null,
    /// Wait after `last_poll` before the next poll.
    wait_us: u64 = 0,
    last_input: ?prism.Instant = null,
    /// The last unapplied text keystroke (re-armed when its query fails).
    pending_edit: ?prism.Instant = null,
    /// Extra wait before retrying a failed debounced query (its back-off).
    edit_wait_us: u64 = 0,
    /// When a change was first noticed and not yet shown.
    stale_since: ?prism.Instant = null,
    fails: u5 = 0,
    err_buf: [96]u8 = undefined,
    /// Refreshes attempted by polls (tests count these: no change must mean none).
    refreshes: usize = 0,

    /// Takes the baseline itself, so build the watcher BEFORE the view's first load: a write during
    /// that load is then newer than the baseline and gets shown. (`hooks.ctx` may be filled in once
    /// the view exists.)
    pub fn init(store: *const data.Data, hooks: Hooks) Watcher {
        return .{ .store = store, .hooks = hooks, .seen = baseline(store) };
    }

    /// The first load failed: commit nothing (all-absent never equals a store's files), so the
    /// first poll retries it.
    pub fn markUnloaded(self: *Watcher) void {
        self.seen = absent;
    }

    fn realClock(self: *const Watcher) prism.Instant {
        const t = Io.Timestamp.now(self.store.io, .awake).toMicroseconds();
        return prism.Instant.fromMicros(@intCast(@max(t, 0)));
    }

    /// The identity now; absent files are null entries. Null on a stat error
    /// that is not FileNotFound (cannot tell).
    pub fn identify(store: *const data.Data) ?Snapshot {
        var s: Snapshot = undefined;
        for (watched, 0..) |p, i| {
            s[i] = if (store.dir.statFile(store.io, p, .{})) |st| Ident.of(st) else |e| switch (e) {
                error.FileNotFound => null,
                else => return null,
            };
        }
        return s;
    }

    /// `identify`, or all-absent when it cannot tell (the first poll then refreshes).
    fn baseline(store: *const data.Data) Snapshot {
        return identify(store) orelse absent;
    }

    /// The user touched the keyboard: defer background refreshes briefly.
    pub fn noteInput(self: *Watcher) void {
        self.last_input = self.clock(self);
    }

    pub fn onInput(ctx: ?*anyopaque) void {
        const self: *Watcher = @ptrCast(@alignCast(ctx.?));
        self.noteInput();
    }

    /// A text keystroke: re-query when typing pauses (`poll` applies it).
    pub fn noteEdit(self: *Watcher) void {
        self.pending_edit = self.clock(self);
    }

    pub fn onEdit(ctx: ?*anyopaque) void {
        const self: *Watcher = @ptrCast(@alignCast(ctx.?));
        self.noteEdit();
    }

    /// Poll if due. Returns whether a refresh succeeded.
    pub fn poll(self: *Watcher, now: prism.Instant) bool {
        if (self.pending_edit) |t| {
            if (now.since(t).us() >= @max(self.debounce_us, self.edit_wait_us)) self.refreshNow() catch |e| {
                // The edit is not applied: retry after a back-off, and say so (not a live-refresh failure).
                self.fails = @min(self.fails + 1, 16);
                self.edit_wait_us = @min(self.interval_us << (self.fails - 1), self.max_backoff_us);
                self.pending_edit = now;
                self.report("refresh failed", e);
            };
        }
        if (self.last_poll) |last| {
            if (now.since(last).us() < self.wait_us) return false;
        }
        self.last_poll = now;
        self.wait_us = self.interval_us;
        const cur = identify(self.store) orelse return false;
        if (eql(cur, self.seen)) {
            self.stale_since = null;
            return false;
        }
        const first_seen = self.stale_since orelse now;
        self.stale_since = first_seen;
        if (self.last_input) |li| {
            if (now.since(li).us() < self.idle_us and now.since(first_seen).us() < self.stale_us) return false;
        }
        self.refreshes += 1;
        return self.run(cur);
    }

    /// A refresh the user triggered: re-read identity, refresh, commit, so the
    /// next poll does not repeat it. Errors propagate to the caller.
    pub fn refreshNow(self: *Watcher) anyerror!void {
        self.pending_edit = null;
        const cur = identify(self.store);
        // Identity moved since the rows were built: this refresh also shows a store change.
        const live = if (cur) |c| !eql(c, self.seen) else false;
        try self.hooks.refresh(self.hooks.ctx, live);
        if (cur) |c| self.commit(c);
        // A success ends a failure streak (back to the base interval); otherwise a longer
        // cost-based wait from the last live refresh stands.
        self.wait_us = if (self.fails != 0) self.interval_us else @max(self.wait_us, self.interval_us);
        self.fails = 0;
        self.edit_wait_us = 0;
    }

    pub fn onRefreshNow(ctx: ?*anyopaque) anyerror!void {
        const self: *Watcher = @ptrCast(@alignCast(ctx.?));
        return self.refreshNow();
    }

    fn commit(self: *Watcher, cur: Snapshot) void {
        self.seen = cur;
        self.stale_since = null;
        self.fails = 0;
    }

    fn run(self: *Watcher, cur: Snapshot) bool {
        const t0 = self.clock(self);
        const res = self.hooks.refresh(self.hooks.ctx, true);
        const t1 = self.clock(self);
        self.last_poll = t1; // the wait counts from when the refresh ENDED
        const took = t1.since(t0).us();
        if (res) |_| {
            self.commit(cur);
            self.wait_us = @min(@max(self.interval_us, took *| 3), self.max_wait_us);
            return true;
        } else |e| {
            self.fail(e);
            // A slow failing refresh still costs the UI: honour `took` like a success.
            self.wait_us = @min(@max(self.wait_us, took *| 3), self.max_backoff_us);
            return false;
        }
    }

    fn fail(self: *Watcher, e: anyerror) void {
        self.fails = @min(self.fails + 1, 16);
        self.wait_us = @min(self.interval_us << (self.fails - 1), self.max_backoff_us);
        self.report("live refresh failed", e);
    }

    fn report(self: *Watcher, what: []const u8, e: anyerror) void {
        const n = self.hooks.note orelse return;
        n(self.hooks.ctx, data.fmtError(&self.err_buf, what, e));
    }

    /// prism's `on_tick` hook (`tick_ctx` = *Watcher).
    pub fn onTick(ctx: ?*anyopaque, tick: prism.Tick) void {
        const self: *Watcher = @ptrCast(@alignCast(ctx.?));
        _ = self.poll(tick.now);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const list_view = @import("list_view.zig");
const detail_view = @import("detail_view.zig");

/// Refresh dispatches, counted.
var calls: usize = 0;

fn viewRefresh(ctx: ?*anyopaque, live: bool) anyerror!void {
    calls += 1;
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    return if (live) v.refreshLive() else v.refresh();
}

fn viewNote(ctx: ?*anyopaque, msg: []const u8) void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    v.setNote(msg);
}

fn us(n: u64) prism.Instant {
    return prism.Instant.fromMicros(n);
}

/// Test clock: a settable "now", and a per-read advance to model a slow refresh.
var fake_now: u64 = 0;
fn fakeClock(_: *const Watcher) prism.Instant {
    return us(fake_now);
}

/// Poll at `t` on the fake clock (a real-clock refresh end would sit far past these small instants).
fn pollAt(w: *Watcher, t: u64) bool {
    fake_now = t;
    return w.poll(us(t));
}

fn viewHooks(v: *list_view.View) Hooks {
    return .{ .ctx = v, .refresh = viewRefresh, .note = viewNote };
}

/// Hooks whose view does not exist yet (the watcher is built before the first load); set `ctx` after.
fn unboundHooks() Hooks {
    return .{ .ctx = null, .refresh = viewRefresh, .note = viewNote };
}

/// A new top-priority task: sorts ahead of every existing row.
const new_line =
    \\{"op":"add","id":"01AAAAAAF0000000000000000F","title":"Late arrival","short":"01AAAAAAF","ts":2000}
    \\{"op":"setPriority","id":"01AAAAAAF0000000000000000F","priority":1,"ts":2001}
    \\
;

fn growLog(tmp: *testing.TmpDir) !void {
    const grown = try std.mem.concat(testing.allocator, u8, &.{ data.fixture_log, new_line });
    defer testing.allocator.free(grown);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = grown });
}

test "an appended line shows up ahead of the cursor and the selection stays on its task" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var w = Watcher.init(&store, unboundHooks()); // before the view's load
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    w.hooks.ctx = v;
    w.clock = fakeClock;
    const rows = v.rowCount();

    v.table.setRowCursor(.at(1));
    const keep = try testing.allocator.dupe(u8, &v.selectedId().?);
    defer testing.allocator.free(keep);

    try testing.expect(!pollAt(&w, 1_000_000)); // nothing changed
    try testing.expectEqual(@as(usize, 0), w.refreshes);

    try growLog(&tmp);
    try testing.expect(pollAt(&w, 2_000_000));
    try testing.expectEqual(@as(usize, 1), w.refreshes);
    try testing.expectEqual(rows + 1, v.rowCount());
    try testing.expectEqual(@as(usize, 2), v.table.row_cursor.index()); // moved down one...
    try testing.expectEqualStrings(keep, &v.selectedId().?); // ...with its task

    try testing.expect(!pollAt(&w, 20_000_000)); // settled: no re-dispatch
    try testing.expectEqual(@as(usize, 1), w.refreshes);
}

test "a refresh keeps the user's sort" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    v.table.clickHeader(4); // title, ascending
    v.table.clickHeader(4); // descending
    const keep = try testing.allocator.dupe(u8, &v.selectedId().?);
    defer testing.allocator.free(keep);
    try growLog(&tmp);
    try v.refresh();
    try testing.expectEqual(@as(?usize, 4), v.table.sort_col);
    try testing.expect(!v.table.sort_asc);
    try testing.expectEqualStrings(keep, &v.selectedId().?);
}

test "a write during the first load is shown (baseline taken before the view)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var w = Watcher.init(&store, unboundHooks());
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    w.hooks.ctx = v;
    try growLog(&tmp); // lands after the baseline, as if during create's load
    try testing.expect(w.poll(us(1_000_000)));
}

test "snapshot and tombstones appearing, changing and vanishing are detected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.clock = fakeClock;

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/snapshot.jsonl", .data = "" });
    try testing.expect(pollAt(&w, 1_000_000)); // appeared (compact's first snapshot)
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/snapshot.jsonl", .data = "\n" });
    try testing.expect(pollAt(&w, 20_000_000)); // replaced
    try tmp.dir.deleteFile(testing.io, ".tracker/snapshot.jsonl");
    try testing.expect(pollAt(&w, 40_000_000)); // vanished
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/tombstones.jsonl", .data = "" });
    try testing.expect(pollAt(&w, 60_000_000)); // tombstones --rebuild
    try testing.expect(!pollAt(&w, 80_000_000));
    try testing.expectEqual(@as(usize, 4), w.refreshes);
}

test "a config.json edit is a change (fixing a malformed config clears its warning)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.clock = fakeClock;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/config.json", .data = "{" });
    try testing.expect(pollAt(&w, 1_000_000));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/config.json", .data = "{}" });
    try testing.expect(pollAt(&w, 20_000_000));
}

test "the poll interval is respected against an injected clock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.interval_us = 500_000;

    try testing.expect(!w.poll(us(10_000_000))); // first poll: baseline unchanged
    try growLog(&tmp);
    try testing.expect(!w.poll(us(10_100_000))); // too soon: change not looked at
    try testing.expect(!w.poll(us(10_499_999)));
    try testing.expectEqual(@as(usize, 0), w.refreshes);
    try testing.expect(w.poll(us(10_500_000)));
    try testing.expectEqual(@as(usize, 1), w.refreshes);
}

test "a slow refresh pushes the next poll out to 3x its duration, capped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.clock = fakeClock;

    // The clock reads t0 = 1.0 s before the refresh and t1 = 2.5 s after it: the
    // fake advances when the hook runs.
    const Slow = struct {
        fn refresh(ctx: ?*anyopaque, live: bool) anyerror!void {
            fake_now += 1_500_000;
            return viewRefresh(ctx, live);
        }
    };
    w.hooks.refresh = Slow.refresh;
    fake_now = 1_000_000;
    try growLog(&tmp);
    try testing.expect(w.poll(us(1_000_000)));
    try testing.expectEqual(@as(u64, 4_500_000), w.wait_us); // 3 x 1.5 s
    try testing.expectEqual(@as(u64, 2_500_000), @backingInt(w.last_poll.?)); // counted from the end

    // A pathological 20 s refresh is capped at 10 s.
    w.hooks.refresh = struct {
        fn f(ctx: ?*anyopaque, live: bool) anyerror!void {
            fake_now += 20_000_000;
            return viewRefresh(ctx, live);
        }
    }.f;
    const s = try std.mem.concat(testing.allocator, u8, &.{ data.fixture_log, new_line, new_line });
    defer testing.allocator.free(s);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = s });
    try testing.expect(!w.poll(us(2_600_000))); // 0.1 s after the refresh ended: not due
    try testing.expect(w.poll(us(2_500_000 + 4_500_000)));
    try testing.expectEqual(@as(u64, 10_000_000), w.wait_us);
}

test "a change is deferred while the user is active, unless stale too long" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.clock = fakeClock;
    fake_now = 10_000_000;
    w.noteInput(); // key at t=10 s
    try growLog(&tmp);

    try testing.expect(!w.poll(us(10_500_000))); // typing 0.5 s ago: deferred
    try testing.expectEqual(@as(usize, 0), w.refreshes);
    fake_now = 11_400_000;
    w.noteInput(); // still typing
    try testing.expect(!w.poll(us(12_000_000))); // 0.6 s since input, stale 1.5 s: deferred
    fake_now = 15_400_000;
    w.noteInput();
    try testing.expect(w.poll(us(15_500_000))); // stale > 5 s: refresh anyway
    try testing.expectEqual(@as(usize, 1), w.refreshes);
}

var fail_n: usize = 0;
fn flaky(ctx: ?*anyopaque, live: bool) anyerror!void {
    if (fail_n > 0) {
        fail_n -= 1;
        return error.OutOfMemory;
    }
    return viewRefresh(ctx, live);
}

test "a failed refresh backs off exponentially, says so, and retries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    fail_n = 2;
    var h = viewHooks(v);
    h.refresh = flaky;
    var w = Watcher.init(&store, h);
    w.clock = fakeClock;
    fake_now = 1_000_000;
    const rows = v.rowCount();
    try growLog(&tmp);

    try testing.expect(!w.poll(us(1_000_000))); // fail 1: wait 750 ms
    try testing.expectEqual(@as(u64, 750_000), w.wait_us);
    try testing.expectEqualStrings("live refresh failed: OutOfMemory", v.msg_buf[0..32]);
    try testing.expectEqual(rows, v.rowCount());
    try testing.expect(!w.poll(us(1_500_000))); // not yet
    try testing.expect(!w.poll(us(1_750_000))); // fail 2: wait 1.5 s
    try testing.expectEqual(@as(u64, 1_500_000), w.wait_us);
    fake_now = 3_250_000;
    try testing.expect(w.poll(us(3_250_000))); // retried, converged
    try testing.expectEqual(rows + 1, v.rowCount());
}

test "a store load failure is not a refusal: the change is retried, not committed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.clock = fakeClock;
    fake_now = 1_000_000;
    const rows = v.rowCount();
    try growLog(&tmp);

    data.test_load_failures = 1;
    try testing.expect(!w.poll(us(1_000_000))); // the load fails: not committed
    try testing.expectEqual(@as(u5, 1), w.fails);
    try testing.expectEqual(rows, v.rowCount());
    try testing.expect(std.mem.startsWith(u8, v.msg_buf[0..], "live refresh failed: "));
    fake_now = 3_000_000;
    try testing.expect(w.poll(us(3_000_000))); // the retry shows the change
    try testing.expectEqual(rows + 1, v.rowCount());
}

test "a store that fails to load at startup opens empty with the failure shown, and the first poll loads it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    data.test_load_failures = 1;
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    try testing.expect(v.startup_error != null);
    try testing.expectEqual(@as(usize, 0), v.rowCount());
    try testing.expect(std.mem.find(u8, v.panes[2], "refresh failed: StoreLoadFailed") != null);
    const d = try detail_view.Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try d.noteFailure(@errorName(v.startup_error.?));
    var w = Watcher.init(&store, viewHooks(v));
    w.markUnloaded(); // what main does after a failed first load
    w.clock = fakeClock;
    fake_now = 1_000_000;
    try testing.expect(w.poll(us(1_000_000)));
    try testing.expectEqual(@as(usize, 3), v.rowCount());
    try testing.expect(std.mem.find(u8, v.panes[2], "refresh failed") == null);
}

test "a user-triggered refresh re-baselines so the poll does not repeat it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.clock = fakeClock;
    v.hooks = .{ .ctx = &w, .user_refresh = Watcher.onRefreshNow, .input = Watcher.onInput };

    try growLog(&tmp);
    for ("Late") |ch| _ = v.search_in.control.on_key.?(&v.search_in.control, ch);
    try testing.expectEqual(@as(usize, 1), v.rowCount()); // the filter query already saw the new row
    try testing.expect(!w.poll(us(1_000_000))); // already shown: nothing to do
    try testing.expectEqual(@as(usize, 0), w.refreshes);
}

fn typeSec(v: *list_view.View) void {
    for ("Sec") |ch| {
        _ = v.search_in.control.on_key.?(&v.search_in.control, ch);
        fake_now += 100_000;
    }
}

fn debounceSetup(v: *list_view.View, w: *Watcher) void {
    w.clock = fakeClock;
    v.hooks = .{ .ctx = w, .user_refresh = Watcher.onRefreshNow, .input = Watcher.onInput, .debounce = Watcher.onEdit };
    fake_now = 1_000_000;
    calls = 0;
}

test "typing re-queries once, after the keystrokes pause" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    debounceSetup(v, &w);
    typeSec(v); // keys at 1.0, 1.1, 1.2 s; now 1.3 s
    try testing.expectEqual(@as(usize, 0), calls);
    try testing.expect(!pollAt(&w, fake_now + 100_000)); // 200 ms after the last key: not yet
    try testing.expectEqual(@as(usize, 0), calls);
    _ = pollAt(&w, fake_now + 200_000);
    try testing.expectEqual(@as(usize, 1), calls);
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --word Sec", v.last_argv.items);
    _ = pollAt(&w, fake_now + 5_000_000);
    try testing.expectEqual(@as(usize, 1), calls); // exactly one query
}

test "a combo change or Enter cancels the pending edit: one query in all" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    debounceSetup(v, &w);

    typeSec(v);
    _ = v.state_cb.control.on_key.?(&v.state_cb.control, prism.KeySentinel.down);
    try testing.expectEqual(@as(usize, 1), calls); // the combo queried at once
    _ = pollAt(&w, fake_now + 1_000_000);
    try testing.expectEqual(@as(usize, 1), calls); // and the edit was not queried again

    calls = 0;
    typeSec(v);
    _ = v.search_in.control.on_key.?(&v.search_in.control, '\r');
    try testing.expectEqual(@as(usize, 1), calls); // Enter queried at once
    _ = pollAt(&w, fake_now + 1_000_000);
    try testing.expectEqual(@as(usize, 1), calls);
}

test "a failed debounced query is re-armed, backed off, and reported as a refresh failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    fail_n = 1;
    var h = viewHooks(v);
    h.refresh = flaky;
    var w = Watcher.init(&store, h);
    debounceSetup(v, &w);
    typeSec(v);
    _ = pollAt(&w, fake_now + 300_000); // the query fails
    try testing.expectEqualStrings("refresh failed: OutOfMemory", v.msg_buf[0..27]);
    try testing.expect(w.pending_edit != null); // not lost
    const after_fail = calls;
    _ = pollAt(&w, fake_now + 400_000); // 400 ms later: inside the 750 ms back-off
    try testing.expectEqual(after_fail, calls);
    _ = pollAt(&w, fake_now + 800_000); // past it: retried
    try testing.expectEqual(after_fail + 1, calls);
    try testing.expect(w.pending_edit == null);
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --word Sec", v.last_argv.items);
}

test "a user refresh keeps a longer cost-based wait" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    var w = Watcher.init(&store, viewHooks(v));
    w.wait_us = 4_000_000;
    try w.refreshNow();
    try testing.expectEqual(@as(u64, 4_000_000), w.wait_us);
}

test "a stat error other than FileNotFound is not 'absent'" {
    // A path component that is a file yields NotDir, not FileNotFound.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker", .data = "x" });
    const store: data.Data = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .owned = false };
    try testing.expect(Watcher.identify(&store) == null);
}
