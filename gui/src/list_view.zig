// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The main pane: open tasks and decisions (never arc roots) as a prism
//! `TableView` (a real list control under `--mode native`), over a filter form,
//! with a `StatusBar` below for load warnings and refusals, which never enter
//! the table. Each filter edit re-dispatches `list` (or `next`) through
//! `data.Data`, with the filters mapped one-to-one onto the verb's flags.
//!
//! The selection is the table's row cursor; `selectedId()` is what a detail
//! pane reads.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const data = @import("data.zig");
const copy = @import("copy.zig");
const DoubleArena = @import("double_arena.zig").DoubleArena;

const Task = data.Task;

/// Which verb supplies the rows.
pub const Order = enum {
    /// `trk list`: effective rank, then id; decisions included.
    list,
    /// `trk next`: the ready frontier in dispatch order (never decisions).
    next,

    pub const labels = [_][]const u8{ "list", "next" };
};

/// The state filter, in combo order. `remaining` is list's default (every
/// not-completed state); `all` is `--all`.
pub const state_labels = [_][]const u8{ "open", "remaining", "blocked", "claimed", "submitted", "done", "dropped", "archived", "all" };

/// The filter form's values. Text fields are borrowed from the controls.
pub const Filters = struct {
    order: Order = .list,
    state: usize = 0, // index into `state_labels`
    tag: []const u8 = "",
    arc: []const u8 = "",
    holder: []const u8 = "",
    priority: []const u8 = "",
    search: []const u8 = "",
};

/// The `extra` argument list for `Data.decode` (the verb and `--json` come from
/// it). Mapping, one filter to one flag:
///   state -> --state <s> | --all | none (list order only; `next` is open work by definition)
///   tag -> --tag <text> (one value, as typed)    arc -> --arc <id>
///   holder -> --holder (list only: `next` refuses it)
///   priority -> --priority    search -> --word <text>
/// plus `--no-body`, and `--kind task[,decision]` so arc roots never appear
/// (`next` rejects a kind list naming decisions, and never holds them anyway).
pub fn buildArgs(arena: Allocator, f: Filters) Allocator.Error![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "--no-body", "--kind", if (f.order == .list) "task,decision" else "task" });
    if (f.order == .list) {
        const s = state_labels[@min(f.state, state_labels.len - 1)];
        if (std.mem.eql(u8, s, "all")) {
            try a.append(arena, "--all");
        } else if (!std.mem.eql(u8, s, "remaining")) {
            try a.appendSlice(arena, &.{ "--state", s });
        }
    }
    if (f.tag.len != 0) try a.appendSlice(arena, &.{ "--tag", f.tag });
    if (f.arc.len != 0) try a.appendSlice(arena, &.{ "--arc", f.arc });
    if (f.holder.len != 0 and f.order == .list) try a.appendSlice(arena, &.{ "--holder", f.holder });
    if (f.priority.len != 0) try a.appendSlice(arena, &.{ "--priority", f.priority });
    if (f.search.len != 0) try a.appendSlice(arena, &.{ "--word", f.search });
    return a.items;
}

/// The first filter field whose value starts with `-`, as a status message, else null. The Cli routes
/// `-h`/`--help` anywhere in a verb's args to help text, and flags take their value as the next arg
/// (there is no `--flag=value` form), so such a value cannot be passed through faithfully.
pub fn dashValue(f: Filters) ?[]const u8 {
    const fields = [_]struct { msg: []const u8, v: []const u8 }{
        .{ .msg = "the tag filter cannot start with '-'", .v = f.tag },
        .{ .msg = "the arc filter cannot start with '-'", .v = f.arc },
        .{ .msg = "the holder filter cannot start with '-'", .v = f.holder },
        .{ .msg = "the priority filter cannot start with '-'", .v = f.priority },
        .{ .msg = "the find filter cannot start with '-'", .v = f.search },
    };
    for (fields) |x| if (x.v.len != 0 and x.v[0] == '-') return x.msg;
    return null;
}

/// The columns, left to right: 80 cells exactly (75 + 5 gutters). Widths are
/// fixed; a pixel host scales them.
pub const columns = [_]prism.Column{
    .{ .title = "Id", .width = 10 },
    .{ .title = "State", .width = 9 },
    .{ .title = "Pri", .width = 3 },
    .{ .title = "Eff", .width = 5 },
    .{ .title = "Title", .width = 34 },
    .{ .title = "Tags", .width = 14 },
};

/// The effective-rank cell, as `trk list` shows it: `N^` when a stronger
/// waiter lifted it, `unset` when stored unset and not lifted, else `N`.
pub fn effText(arena: Allocator, t: Task) ![]const u8 {
    if (t.lifted()) return arena.print("{d}^", .{t.effective_priority});
    if (t.priority == null) return "unset";
    return arena.print("{d}", .{t.effective_priority});
}

pub fn priText(arena: Allocator, t: Task) ![]const u8 {
    const p = t.priority orelse return "-";
    return arena.print("{d}", .{p});
}

/// An open decision shows as `decision` (its state is `open`, its nature is not
/// work `next` would hand out).
fn stateText(t: Task) []const u8 {
    if (t.decision and std.mem.eql(u8, t.state, "open")) return "decision";
    return t.state;
}

pub fn joinTags(arena: Allocator, tags: []const []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (tags, 0..) |tg, i| {
        if (i != 0) try b.append(arena, ' ');
        try b.append(arena, '#');
        try b.appendSlice(arena, tg);
    }
    return b.items;
}

pub const firstLine = struct {
    fn of(s: []const u8) []const u8 {
        const t = std.mem.trim(u8, s, " \t\r\n");
        const end = std.mem.findScalar(u8, t, '\n') orelse t.len;
        return t[0..end];
    }
}.of;

/// `s` cut to at most `max` bytes without splitting a UTF-8 sequence.
fn truncUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// A refresh hook with its context (the `after_refresh`/`after_ctx` pair).
pub const AfterRefresh = struct {
    f: ?*const fn (ctx: ?*anyopaque, store_changed: bool) void = null,
    ctx: ?*anyopaque = null,
};

pub const View = struct {
    /// The filters (five inputs, two combos) and the table: the length of `focusOrder`.
    pub const focus_len = 8;

    gpa: Allocator,
    store: *const data.Data,

    /// Double-buffered row memory: the front backs what the table points at now (cells, `RowItem`s,
    /// `ids`); a refresh builds the next rows into the back and commits only once `setRows` has
    /// succeeded, so a failure anywhere leaves the previous rows intact.
    arenas: DoubleArena,
    /// Test hook: fail with `OutOfMemory` while building row index `n`.
    fail_build_at: if (builtin.is_test) ?usize else void = if (builtin.is_test) null else {},
    ids: []const []const u8 = &.{},
    /// Tombstone rows the last query matched (shown in the status bar, not the table).
    compacted: usize = 0,
    /// Rows the last query returned that did not decode (schema drift); skipped, not fatal.
    undecodable: usize = 0,
    /// True while `refreshLive` runs: the store changed under us (vs a filter edit).
    live: bool = false,

    // The filter form.
    state_cb: prism.ComboBox,
    order_cb: prism.ComboBox,
    tag_in: prism.TextInput,
    arc_in: prism.TextInput,
    holder_in: prism.TextInput,
    priority_in: prism.TextInput,
    search_in: prism.TextInput,
    labels: [7]prism.TextBlock,
    form_kids: [14]*prism.Control,
    form: prism.Grid,

    table: prism.TableView,
    status: prism.StatusBar,
    panes: [3][]const u8,
    count_buf: [64]u8 = undefined,
    info_buf: [96]u8 = undefined,
    msg_buf: [200]u8 = undefined,
    /// Why the first load failed (null: it did not); see `create`.
    startup_error: ?anyerror = null,

    dock_kids: [3]*prism.Control,
    dock: prism.DockPanel,
    focus_kids: [focus_len]*prism.Control,
    /// The focus order, shared with `runApp` (`Options.ring`) so `hostKey` can see the focused control.
    ring: prism.FocusRing,

    /// Every host hook. `ctx` is the live-refresh watcher's: `input` fires on a key or filter
    /// edit (a background refresh defers while the user is active); `user_refresh` replaces a
    /// direct `refresh` from a combo or Enter so the watcher can re-baseline; `debounce`
    /// replaces it for a text keystroke (the watcher re-queries once typing pauses).
    /// `after_refresh` (with its own `after_ctx`: the detail pane) runs after every successful
    /// refresh; `store_changed` says the store changed rather than a filter.
    hooks: struct {
        ctx: ?*anyopaque = null,
        input: ?*const fn (?*anyopaque) void = null,
        user_refresh: ?*const fn (?*anyopaque) anyerror!void = null,
        debounce: ?*const fn (?*anyopaque) void = null,
        after_ctx: ?*anyopaque = null,
        after_refresh: ?*const fn (ctx: ?*anyopaque, store_changed: bool) void = null,
    } = .{},

    /// Last dispatch, for the status line and tests: the verb and its flags.
    last_argv: std.ArrayList(u8) = .empty,

    /// The table's own `on_keystroke`, which `tableKey` wraps (Ctrl+C copies the id; every other key is the table's).
    table_key: *const fn (*prism.Control, prism.Keystroke) bool = undefined,
    /// The "Copy ID" row menu, shared with the arc tree (`main` sets it; null: Ctrl+C still copies, no menu).
    copy_menu: ?*copy.Menu = null,

    /// Count and info panes size to their text (re-fit on every layout); the last pane takes the rest and truncates, with a native tooltip.
    const pane_sizes = [_]prism.StatusBar.PaneWidth{ .fit, .fit };

    const form_cols = [_]prism.Track{ .{ .fixed = 9 }, .{ .fixed = 16 }, .{ .fixed = 8 }, .{ .fixed = 16 }, .{ .fixed = 8 }, .{ .fixed = 16 } };
    const form_rows = [_]prism.Track{ .auto, .auto, .auto };
    const form_place = [_]prism.GridPos{
        .{ .row = 0, .col = 0 }, .{ .row = 0, .col = 1 }, // state
        .{ .row = 0, .col = 2 }, .{ .row = 0, .col = 3 }, // order
        .{ .row = 1, .col = 0 }, .{ .row = 1, .col = 1 }, // tag
        .{ .row = 1, .col = 2 }, .{ .row = 1, .col = 3 }, // arc
        .{ .row = 1, .col = 4 }, .{ .row = 1, .col = 5 }, // holder
        .{ .row = 2, .col = 0 }, .{ .row = 2, .col = 1 }, // priority
        .{ .row = 2, .col = 2 }, .{ .row = 2, .col = 3 }, // search
    };

    /// Build the view (heap, so the controls' cross-pointers stay valid) and
    /// load the first page of rows.
    pub fn create(gpa: Allocator, store: *const data.Data) !*View {
        const v = try gpa.create(View);
        errdefer gpa.destroy(v);
        v.* = .{
            .gpa = gpa,
            .store = store,
            .arenas = DoubleArena.init(gpa),
            .state_cb = prism.ComboBox.initNamed("state", &state_labels),
            .order_cb = prism.ComboBox.initNamed("order", &Order.labels),
            .tag_in = prism.TextInput.init(),
            .arc_in = prism.TextInput.init(),
            .holder_in = prism.TextInput.init(),
            .priority_in = prism.TextInput.init(),
            .search_in = prism.TextInput.init(),
            .labels = .{
                prism.TextBlock.init("state"), prism.TextBlock.init("order"),  prism.TextBlock.init("tag"),
                prism.TextBlock.init("arc"),   prism.TextBlock.init("holder"), prism.TextBlock.init("priority"),
                prism.TextBlock.init("find"),
            },
            .form_kids = undefined,
            .form = undefined,
            .table = undefined,
            .status = undefined,
            .panes = .{ "", "", "" },
            .dock_kids = undefined,
            .dock = undefined,
            .focus_kids = undefined,
            .ring = undefined,
        };
        errdefer v.arenas.deinit();
        errdefer v.last_argv.deinit(gpa);
        v.state_cb.on_change = onCombo;
        v.order_cb.on_change = onCombo;
        v.state_cb.control.ctx = v;
        v.order_cb.control.ctx = v;
        inline for (.{ &v.tag_in, &v.arc_in, &v.holder_in, &v.priority_in, &v.search_in }) |ti| {
            ti.on_change = onText; // the TUI re-queries per keystroke
            ti.on_submit = onSubmit; // Enter; a native EDIT's keystrokes arrive as `on_change` (EN_CHANGE) like the TUI's
            ti.control.ctx = v;
        }
        v.form_kids = .{
            &v.labels[0].control, &v.state_cb.control,
            &v.labels[1].control, &v.order_cb.control,
            &v.labels[2].control, &v.tag_in.control,
            &v.labels[3].control, &v.arc_in.control,
            &v.labels[4].control, &v.holder_in.control,
            &v.labels[5].control, &v.priority_in.control,
            &v.labels[6].control, &v.search_in.control,
        };
        v.form = try prism.Grid.init(&form_cols, &form_rows, &v.form_kids, &form_place);

        v.table = try prism.TableView.init(v.arenas.frontAllocator(), &columns, &.{});
        v.status = prism.StatusBar.initSized(&v.panes, &pane_sizes);
        v.dock_kids = .{ &v.form.control, &v.status.control, &v.table.control };
        v.dock = prism.DockPanel.init(&v.dock_kids);
        v.dock.docks = &.{ .top, .bottom, .top };
        v.focus_kids = .{
            &v.state_cb.control,  &v.order_cb.control,    &v.tag_in.control,    &v.arc_in.control,
            &v.holder_in.control, &v.priority_in.control, &v.search_in.control, &v.table.control,
        };
        v.ring = prism.FocusRing.init(&v.focus_kids);
        v.table_key = v.table.control.on_keystroke.?;
        v.table.control.on_keystroke = tableKey;
        v.table.on_context = onContext;
        // A store that will not load at startup must not take the window down: open empty, say why, and
        // leave `startup_error` for the host, which keeps the watcher's baseline uncommitted so its
        // normal retry loads the store once it can.
        v.refresh() catch |e| {
            if (e == error.OutOfMemory) return e;
            v.startup_error = e;
            v.noteError(e);
        };
        return v;
    }

    pub fn destroy(self: *View) void {
        self.last_argv.deinit(self.gpa);
        self.arenas.deinit();
        self.gpa.destroy(self);
    }

    pub fn root(self: *View) *prism.Control {
        return &self.dock.control;
    }

    /// Tab order: the filters, then the table.
    pub fn focusOrder(self: *View) *const [focus_len]*prism.Control {
        return &self.focus_kids;
    }

    /// `Options.on_keystroke` hook, offered every terminal key ahead of the focus ring: it stamps the
    /// keypress (so a live refresh defers) and claims nothing. Arrows need no claim: prism's arrow rule
    /// (`FocusRing.handleArrow`) offers each to the focused control first (a combo cycles, the table moves its
    /// cursor, a text field its caret) and moves focus only when that control declines.
    pub fn hostKey(ctx: ?*anyopaque, _: prism.Keystroke) bool {
        const v: *View = @ptrCast(@alignCast(ctx.?));
        if (v.hooks.input) |f| f(v.hooks.ctx);
        return false;
    }

    pub fn filters(self: *const View) Filters {
        return .{
            .order = if (self.order_cb.selectedIndex() == 0) .list else .next,
            .state = self.state_cb.selectedIndex(),
            .tag = self.tag_in.slice(),
            .arc = self.arc_in.slice(),
            .holder = self.holder_in.slice(),
            .priority = self.priority_in.slice(),
            .search = self.search_in.slice(),
        };
    }

    pub fn rowCount(self: *const View) usize {
        return self.ids.len;
    }

    /// The full id of the row under the cursor (what the detail pane shows), or null on an empty
    /// table. A copy: it stays valid across a `refresh`.
    pub fn selectedId(self: *const View) ?data.Id {
        if (self.ids.len == 0) return null;
        const d = self.table.sortedRow(self.table.row_cursor).index();
        return if (d < self.ids.len) data.idFrom(self.ids[d]) else null;
    }

    /// Re-dispatch with the current filters and replace the rows. The cursor
    /// stays on the same task when it is still listed. A refusal (a half-typed
    /// arc id, say) keeps the previous rows and selection and shows its first
    /// line in the status bar.
    pub fn refresh(self: *View) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const f = self.filters();
        if (dashValue(f)) |msg| {
            // Not dispatched (the Cli would answer with help text): keep the rows, say why.
            self.setStatus(f, self.ids.len, self.compacted, self.undecodable, msg);
            if (self.live) if (self.hooks.after_refresh) |cb| cb(self.hooks.after_ctx, true);
            return;
        }
        const extra = try buildArgs(sa, f);
        const verb = if (f.order == .list) "list" else "next";

        self.last_argv.clearRetainingCapacity();
        try self.last_argv.print(self.gpa, "{s} --json", .{verb});
        for (extra) |a| try self.last_argv.print(self.gpa, " {s}", .{a});

        var reply = try self.store.decode(data.TaskList, verb, extra);
        defer reply.deinit();

        if (reply.refusal()) |r| {
            self.setStatus(f, self.ids.len, self.compacted, self.undecodable, firstLine(r));
            // The watcher records this store change as seen when we return OK, so the arc tree and the pane
            // must still hear of it (they do not depend on this list's filter): rows stay, hook runs.
            if (self.live) if (self.hooks.after_refresh) |cb| cb(self.hooks.after_ctx, true);
            return;
        }
        const tasks = reply.value().?.tasks;

        // The cursor's task, kept across the arena reset.
        const keep = self.selectedId();
        // `setRows` drops the user's sort; restore it below through `clickHeader` (public).
        const sort_col = self.table.sort_col;
        const sort_asc = self.table.sort_asc;

        // Build into the spare arena. `setRows` allocates its row items from `table.alloc` (captured
        // at `init`), which `begin` points at the spare too; it builds everything before it touches
        // the table, so a failure (`abort`) leaves the table on the front arena's rows, untouched.
        const ra = self.arenas.begin(&self.table.alloc);
        errdefer self.arenas.abort();
        const rows = try ra.alloc([]const []const u8, tasks.len);
        const ids = try ra.alloc([]const u8, tasks.len);
        for (tasks, 0..) |t, i| {
            if (builtin.is_test and self.fail_build_at == i) return error.OutOfMemory;
            const cells = try ra.alloc([]const u8, columns.len);
            cells[0] = try ra.dupe(u8, t.short);
            cells[1] = try ra.dupe(u8, stateText(t));
            cells[2] = try priText(ra, t);
            cells[3] = try effText(ra, t);
            cells[4] = try ra.dupe(u8, t.title);
            cells[5] = try joinTags(ra, t.tags);
            rows[i] = cells;
            ids[i] = try ra.dupe(u8, t.id);
        }
        try self.table.setRows(&columns, rows);
        // The table now points only into the back arena: swap, and free the old rows.
        self.arenas.commit();
        self.ids = ids;
        if (sort_col) |sc| {
            self.table.clickHeader(sc); // ascending
            if (!sort_asc) self.table.clickHeader(sc); // same column again flips it
        }
        if (keep) |*k| _ = self.selectId(k);

        const note = if (f.order == .next and f.holder.len != 0) "holder filter does not apply to next" else firstLine(reply.warnings);
        self.compacted = reply.value().?.compacted;
        self.undecodable = reply.value().?.undecodable;
        self.setStatus(f, tasks.len, self.compacted, self.undecodable, note);
        if (self.hooks.after_refresh) |cb| cb(self.hooks.after_ctx, self.live);
    }

    /// `refresh` because the store changed (the watcher's call): the detail pane re-shows its task.
    pub fn refreshLive(self: *View) !void {
        self.live = true;
        defer self.live = false;
        return self.refresh();
    }

    /// Move the row cursor to the task `id` (full id) when it is listed; false when it is not.
    pub fn selectId(self: *View, id: []const u8) bool {
        for (self.ids, 0..) |x, data_idx| {
            if (!std.mem.eql(u8, x, id)) continue;
            for (0..self.ids.len) |d| {
                if (self.table.sortedRow(.at(d)).index() != data_idx) continue;
                self.table.setRowCursor(.at(d));
                return true;
            }
        }
        return false;
    }

    /// The view that owns table control `c`. The table's `Control.ctx` is the detail pane's (it follows the
    /// cursor through it), so these hooks find their view by position instead.
    fn fromTable(c: *prism.Control) *View {
        const tv: *prism.TableView = @fieldParentPtr("control", c);
        return @fieldParentPtr("table", tv);
    }

    fn notifier(self: *View) copy.Notify {
        return .{ .ctx = self, .f = noteCtx };
    }

    fn noteCtx(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *View = @ptrCast(@alignCast(ctx.?));
        self.setNote(msg);
    }

    /// Copy the selected task's full id to the clipboard (Ctrl+C, or the row menu's "Copy ID"); the status
    /// line says what happened.
    pub fn copySelectedId(self: *View) void {
        const id = self.selectedId();
        copy.copyId(data.idSlice(&id) orelse "", self.notifier());
    }

    /// The table's keys: Ctrl+C (`copy.isCopyChord`: the chord a terminal's ETX decodes to when it is not a quit
    /// key, and what the native pump offers a focused list) copies; everything else is the table's own.
    fn tableKey(c: *prism.Control, ks: prism.Keystroke) bool {
        const self = fromTable(c);
        if (copy.isCopyChord(ks)) {
            self.stampInput();
            self.copySelectedId();
            return true;
        }
        return self.table_key(c, ks);
    }

    /// A right-click, the Menu key or Shift+F10 on the table (prism's `on_context`: the row is already the
    /// cursor row, `row` is its DATA row; null on the header or below the rows).
    fn onContext(c: *prism.Control, row: ?prism.DataRow, x: u16, y: u16, _: ?*anyopaque) void {
        const self = fromTable(c);
        self.stampInput();
        const d = (row orelse return).index();
        if (d >= self.ids.len) return;
        const menu = self.copy_menu orelse return;
        _ = menu.openFor(c, x, y, self.ids[d], self.notifier());
    }

    /// A refresh the user asked for (a filter edit), through the host's hook when set.
    fn userRefresh(self: *View) void {
        if (self.hooks.user_refresh) |f| {
            f(self.hooks.ctx) catch |e| self.noteError(e);
        } else self.refresh() catch |e| self.noteError(e);
    }

    fn noteError(self: *View, e: anyerror) void {
        var buf: [64]u8 = undefined;
        self.setNote(data.fmtError(&buf, "refresh failed", e));
    }

    /// Replace the status bar's message (the watcher reports a failed live refresh here).
    pub fn setNote(self: *View, msg: []const u8) void {
        self.setStatus(self.filters(), self.ids.len, self.compacted, self.undecodable, msg);
    }

    /// Count, what is shown, and one short message (a refusal, a note or the
    /// first load warning).
    pub fn setStatus(self: *View, f: Filters, count: usize, compacted: usize, undecodable: usize, msg: []const u8) void {
        const c = (if (compacted == 0 and undecodable == 0)
            std.mem.print(&self.count_buf, "{d} rows", .{count})
        else if (undecodable == 0)
            std.mem.print(&self.count_buf, "{d} rows (+{d} compacted)", .{ count, compacted })
        else if (compacted == 0)
            std.mem.print(&self.count_buf, "{d} rows (+{d} undecodable)", .{ count, undecodable })
        else
            std.mem.print(&self.count_buf, "{d} (+{d} cmp +{d} bad)", .{ count, compacted, undecodable })) catch "";
        const info = if (f.order == .list)
            std.mem.print(&self.info_buf, "list, state {s}", .{state_labels[@min(f.state, state_labels.len - 1)]}) catch ""
        else
            std.mem.print(&self.info_buf, "next (decisions not listed)", .{}) catch "";
        const m = truncUtf8(msg, self.msg_buf.len);
        @memcpy(self.msg_buf[0..m.len], m);
        self.panes = .{ c, info, self.msg_buf[0..m.len] };
        self.status.control.invalidate(.visual);
    }

    fn onCombo(c: *prism.Control, _: usize, ctx: ?*anyopaque) void {
        _ = c;
        const v: *View = @ptrCast(@alignCast(ctx.?));
        v.stampInput();
        v.userRefresh();
    }

    fn onText(c: *prism.Control, _: []const u8, ctx: ?*anyopaque) void {
        _ = c;
        const v: *View = @ptrCast(@alignCast(ctx.?));
        v.stampInput();
        if (v.hooks.debounce) |f| f(v.hooks.ctx) else v.userRefresh();
    }

    fn onSubmit(c: *prism.Control, _: []const u8, ctx: ?*anyopaque) void {
        _ = c;
        const v: *View = @ptrCast(@alignCast(ctx.?));
        v.stampInput();
        v.userRefresh();
    }

    /// Filter edits count as input too (native mode never runs the host's `Options.on_keystroke`, `hostKey`).
    fn stampInput(self: *View) void {
        if (self.hooks.input) |f| f(self.hooks.ctx);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn typeInto(ti: *prism.TextInput, text: []const u8) void {
    for (text) |ch| _ = ti.control.keystroke(.char(ch));
}

/// Render `v` into an `w`x`h` cell surface; caller frees the returned dump.
fn render(v: *View, w: u16, h: u16) ![]u8 {
    return data.renderRoot(v.root(), w, h, false);
}

test "buildArgs maps each filter onto its list flag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const joined = struct {
        fn of(al: Allocator, args: []const []const u8) ![]u8 {
            return std.mem.join(al, " ", args);
        }
    }.of;
    try testing.expectEqualStrings("--no-body --kind task,decision --state open", try joined(a, try buildArgs(a, .{})));
    try testing.expectEqualStrings(
        "--no-body --kind task,decision --state blocked --tag gui,x --arc 01AAAAAAA --holder me --priority 1..3 --word hello world",
        try joined(a, try buildArgs(a, .{ .state = 2, .tag = "gui,x", .arc = "01AAAAAAA", .holder = "me", .priority = "1..3", .search = "hello world" })),
    );
    try testing.expectEqualStrings("--no-body --kind task,decision --all", try joined(a, try buildArgs(a, .{ .state = 8 })));
    try testing.expectEqualStrings("--no-body --kind task,decision", try joined(a, try buildArgs(a, .{ .state = 1 })));
    // next: no --state (it is open work by definition), and no decisions kind.
    try testing.expectEqualStrings("--no-body --kind task --tag gui", try joined(a, try buildArgs(a, .{ .order = .next, .state = 5, .tag = "gui" })));
    // next refuses --holder, so it is left out.
    try testing.expectEqualStrings("--no-body --kind task", try joined(a, try buildArgs(a, .{ .order = .next, .holder = "me" })));
}

test "a filter value starting with '-' is refused in the GUI, not sent to the Cli as help" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    const rows = v.rowCount();
    const argv_before = try testing.allocator.dupe(u8, v.last_argv.items);
    defer testing.allocator.free(argv_before);
    inline for (.{ &v.tag_in, &v.arc_in, &v.holder_in, &v.priority_in, &v.search_in }) |ti| {
        ti.setText("-h");
        try v.refresh();
        try testing.expectEqual(rows, v.rowCount());
        try testing.expect(std.mem.find(u8, v.panes[2], "cannot start with '-'") != null);
        try testing.expectEqualStrings(argv_before, v.last_argv.items); // never dispatched
        ti.setText("");
    }
}

test "the view lists open tasks and decisions, not arc roots or done work" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();

    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open", v.last_argv.items);
    try testing.expectEqual(@as(usize, 3), v.rowCount()); // B, C, the decision

    const dump = try render(v, 100, 20);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.find(u8, dump, "Id") != null);
    try testing.expect(std.mem.find(u8, dump, "Title") != null);
    try testing.expect(std.mem.find(u8, dump, "01AAAAAAB") != null);
    try testing.expect(std.mem.find(u8, dump, "First task") != null);
    try testing.expect(std.mem.find(u8, dump, "#gui #x") != null);
    try testing.expect(std.mem.find(u8, dump, "decision") != null); // the open decision's state cell
    try testing.expect(std.mem.find(u8, dump, "A decision") != null);
    try testing.expect(std.mem.find(u8, dump, "Arc root") == null);
    try testing.expect(std.mem.find(u8, dump, "Finished") == null);
    try testing.expect(std.mem.find(u8, dump, "3 rows") != null);
}

test "rank cells: stored, unset and lifted (N^)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // B needs C, and B has rank 1: C (stored 3) is lifted to 1.
    try tmp.dir.createDirPath(testing.io, ".tracker");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".tracker/log.jsonl",
        .data = data.fixture_log ++
            \\{"op":"setPriority","id":"01AAAAAAB0000000000000000B","priority":1,"ts":2000}
            \\
        ,
    });
    const store: data.Data = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .owned = false };
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    const rows = v.table.rows;
    // list order: effective rank first: B (1), C (1^), decision (unset).
    try testing.expectEqualStrings("01AAAAAAB", rows[0][0]);
    try testing.expectEqualStrings("1", rows[0][2]);
    try testing.expectEqualStrings("1", rows[0][3]);
    try testing.expectEqualStrings("01AAAAAAC", rows[1][0]);
    try testing.expectEqualStrings("3", rows[1][2]);
    try testing.expectEqualStrings("1^", rows[1][3]);
    try testing.expectEqualStrings("-", rows[2][2]);
    try testing.expectEqualStrings("unset", rows[2][3]);
}

test "changing a filter re-dispatches with the right argv and rows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();

    typeInto(&v.tag_in, "gui");
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --tag gui", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.b, &v.selectedId().?);

    v.tag_in.setText(""); // silent load: no callback, so refresh by hand
    try v.refresh();
    typeInto(&v.search_in, "Second");
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --word Second", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.c, &v.selectedId().?);

    // The order combo: next lists only what is ready (C; B waits on it, decisions are withheld).
    v.search_in.setText("");
    v.order_cb.setIndex(1);
    try testing.expectEqualStrings("next --json --no-body --kind task", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.c, &v.selectedId().?);
    const dump = try render(v, 100, 20);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.find(u8, dump, "next (decisions not listed)") != null);

    // The state combo (list order): done work.
    v.order_cb.setIndex(0);
    v.state_cb.setIndex(5); // done
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state done", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.done, &v.selectedId().?);
}

/// A key through the routing the real terminal loop uses (`prism.routeLoopKey`
/// with this view's hook and ring, `raw_arrows = false`).
fn press(v: *View, ks: prism.Keystroke) void {
    _ = prism.routeLoopKey(null, .{ .f = View.hostKey, .ctx = v }, &v.ring, ks, false);
}

fn tabTo(v: *View, ctrl: *prism.Control) void {
    var guard: usize = 0;
    while (v.ring.focused().? != ctrl and guard < 20) : (guard += 1) press(v, data.keys.tab);
    std.debug.assert(v.ring.focused().? == ctrl);
}

test "arrows drive the focused combo and table through the loop's routing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    const K = data.keys;

    // Initial focus is the state combo: Down picks the next state and re-queries.
    try testing.expect(v.ring.focused().? == &v.state_cb.control);
    press(v, K.down);
    try testing.expectEqual(@as(usize, 1), v.state_cb.selectedIndex());
    try testing.expect(v.ring.focused().? == &v.state_cb.control); // focus did not move
    try testing.expectEqualStrings("list --json --no-body --kind task,decision", v.last_argv.items); // "remaining"
    press(v, K.up);
    try testing.expectEqual(@as(usize, 0), v.state_cb.selectedIndex());

    // Left/Right are not the combo's: they move focus.
    press(v, K.right);
    try testing.expect(v.ring.focused().? == &v.order_cb.control);
    press(v, K.down);
    try testing.expectEqualStrings("next --json --no-body --kind task", v.last_argv.items);
    press(v, K.up);

    // In a text field Left/Right are the caret, Up/Down move focus.
    tabTo(v, &v.tag_in.control);
    press(v, .char('a'));
    press(v, .char('b'));
    press(v, K.left);
    try testing.expect(v.ring.focused().? == &v.tag_in.control);
    try testing.expectEqual(@as(usize, 1), v.tag_in.ed.caret);
    press(v, K.down);
    try testing.expect(v.ring.focused().? == &v.arc_in.control);
    v.tag_in.setText("");
    try v.refresh();

    // The table: Down/Up move the cursor, selectedId follows.
    tabTo(v, &v.table.control);
    const first = try testing.allocator.dupe(u8, &v.selectedId().?);
    defer testing.allocator.free(first);
    press(v, K.down);
    try testing.expect(v.ring.focused().? == &v.table.control);
    const keep = v.selectedId().?;
    try testing.expect(!std.mem.eql(u8, first, &keep));
    try v.refresh();
    try testing.expectEqualStrings(&keep, &v.selectedId().?);
    press(v, K.up);
    try testing.expectEqualStrings(first, &v.selectedId().?);
}

test "typing q in a filter is text, and Enter submits (the native path)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    tabTo(v, &v.search_in.control);
    press(v, .char('q'));
    try testing.expectEqualStrings("q", v.search_in.slice());
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --word q", v.last_argv.items);

    // Text set programmatically (no keystroke), then Enter: the submit path re-queries.
    v.search_in.setText("Second");
    press(v, data.keys.enter);
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --word Second", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
}

test "a refusal keeps the previous rows and shows its first line, UTF-8 intact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/config.json", .data = "{not json" });
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    try testing.expectEqual(@as(usize, 3), v.rowCount());
    {
        const dump = try render(v, 100, 20);
        defer testing.allocator.free(dump);
        // The warning is on the status bar's row (the last), not in the table.
        const last = std.mem.findLast(u8, dump[0 .. dump.len - 1], "\n").?;
        try testing.expect(std.mem.find(u8, dump[last..], "malformed") != null);
    }

    const before = try testing.allocator.dupe(u8, &v.selectedId().?);
    defer testing.allocator.free(before);
    v.priority_in.setText("bogus");
    try v.refresh();
    try testing.expectEqual(@as(usize, 3), v.rowCount()); // kept
    try testing.expectEqualStrings(before, &v.selectedId().?);
    const dump = try render(v, 100, 20);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.find(u8, dump, "3 rows") != null);
    try testing.expect(std.mem.find(u8, dump, "priority") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(v.msg_buf[0..v.panes[2].len]));
}

test "truncUtf8 never splits a sequence" {
    try testing.expectEqualStrings("a", truncUtf8("a\xe2\x80\x94b", 2)); // cut inside the em dash
    try testing.expectEqualStrings("a\xe2\x80\x94", truncUtf8("a\xe2\x80\x94b", 4));
    try testing.expectEqualStrings("abc", truncUtf8("abc", 9));
}

test "next order says the holder filter does not apply" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    v.holder_in.setText("me");
    v.order_cb.setIndex(1);
    try testing.expectEqualStrings("next --json --no-body --kind task", v.last_argv.items);
    try testing.expectEqualStrings("holder filter does not apply to next", v.panes[2]);
}

test "an 80-column terminal shows every column" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    const dump = try render(v, 80, 24);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.find(u8, dump, "Tags") != null);
    try testing.expect(std.mem.find(u8, dump, "#gui") != null);
}

test "compacted matches show in the status count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    v.setStatus(v.filters(), 3, 2, 0, "");
    try testing.expectEqualStrings("3 rows (+2 compacted)", v.panes[0]);
}

test "undecodable rows show in the status count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    v.setStatus(v.filters(), 3, 0, 2, "");
    try testing.expectEqualStrings("3 rows (+2 undecodable)", v.panes[0]);
    v.setStatus(v.filters(), 3, 1, 2, "");
    try testing.expectEqualStrings("3 (+1 cmp +2 bad)", v.panes[0]);
}

test "a failure while building rows leaves the previous rows intact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    const before = try testing.allocator.dupe(u8, &v.selectedId().?);
    defer testing.allocator.free(before);
    const front = v.arenas.front;

    v.fail_build_at = 1;
    v.search_in.setText("task"); // narrows the query, so the failed rebuild differs from what is shown
    try testing.expectError(error.OutOfMemory, v.refresh());
    try testing.expectEqual(front, v.arenas.front);
    // The table still allocates from the live front arena, not the abandoned back one.
    try testing.expect(v.table.alloc.ptr == v.arenas.frontAllocator().ptr);
    try testing.expectEqual(@as(usize, 3), v.rowCount());
    try testing.expectEqualStrings(before, &v.selectedId().?);
    {
        const dump = try render(v, 100, 20);
        defer testing.allocator.free(dump);
        try testing.expect(std.mem.find(u8, dump, "A decision") != null); // old rows, still drawable
    }

    v.fail_build_at = null;
    try v.refresh();
    try testing.expectEqual(@as(usize, 2), v.rowCount());
    try testing.expect(v.arenas.front != front);
    try testing.expect(v.table.alloc.ptr == v.arenas.frontAllocator().ptr);
    const dump = try render(v, 100, 20);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.find(u8, dump, "A decision") == null);
}

test "Ctrl+C copies the selected task's full id; the status line says so; other keys stay the table's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    var clip = copy.FakeClip{};
    clip.install();
    defer clip.uninstall();
    const k = v.table.control.on_keystroke.?;

    const first = v.selectedId().?;
    try testing.expectEqual(@as(usize, 26), first.len);
    try testing.expect(k(&v.table.control, data.keys.ctrl_c));
    try testing.expectEqualStrings(&first, clip.got());
    var msg: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&msg, "copied {s}", .{first}), v.panes[2]);

    // The table still moves its cursor; the next Ctrl+C copies the NEW selection.
    try testing.expect(k(&v.table.control, data.keys.down));
    try testing.expect(!std.mem.eql(u8, &first, &v.selectedId().?));
    try testing.expect(k(&v.table.control, data.keys.ctrl_c));
    try testing.expectEqualStrings(&v.selectedId().?, clip.got());
}

test "Ctrl+C on an empty table, or on a host with no clipboard, says so and copies nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    const k = v.table.control.on_keystroke.?;

    try testing.expect(k(&v.table.control, data.keys.ctrl_c)); // nothing installed
    try testing.expect(std.mem.startsWith(u8, v.panes[2], "copy unavailable"));

    var clip = copy.FakeClip{};
    clip.install();
    defer clip.uninstall();
    v.search_in.setText("no such task anywhere");
    try v.refresh();
    try testing.expectEqual(@as(usize, 0), v.rowCount());
    try testing.expect(k(&v.table.control, data.keys.ctrl_c));
    try testing.expectEqualStrings("nothing to copy", v.panes[2]);
    try testing.expectEqual(@as(usize, 0), clip.calls);
}

test "the table's context request opens Copy ID for the right-clicked record, under a sort too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    var clip = copy.FakeClip{};
    clip.install();
    defer clip.uninstall();
    const menu = try copy.Menu.create(testing.allocator);
    defer menu.destroy(testing.allocator);
    menu.layer.bounds = .{ .w = 100, .h = 30 }; // as the terminal projection publishes before any key or click
    v.copy_menu = menu;

    // Sort by title descending: display order no longer matches the ids' data order.
    v.table.clickHeader(4);
    v.table.clickHeader(4);
    for (0..v.rowCount()) |d| {
        const want = v.ids[v.table.sortedRow(.at(d)).index()];
        try testing.expect(v.table.requestContext(.at(d), 2, 3));
        try testing.expect(menu.isOpen());
        try testing.expectEqualStrings(want, menu.current());
        try testing.expectEqualStrings(want, &v.selectedId().?); // a right-clicked row is selected
    }

    // Choosing the row copies that id and reports it in the status line.
    try testing.expect(menu.menu.control.keystroke(data.keys.enter));
    try testing.expectEqualStrings(&v.selectedId().?, clip.got());
    try testing.expect(std.mem.startsWith(u8, v.panes[2], "copied "));

    // The header or the blank area (a null row) offers nothing and moves nothing.
    menu.close();
    const before = v.selectedId().?;
    _ = v.table.on_context.?(&v.table.control, null, 0, 0, v.table.control.ctx);
    try testing.expect(!menu.isOpen());
    try testing.expectEqualStrings(&before, &v.selectedId().?);
}
