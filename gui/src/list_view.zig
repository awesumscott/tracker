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

const std = @import("std");
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const data = @import("data.zig");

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
///   tag -> --tag (comma-separated values repeat it)    arc -> --arc <id>
///   holder -> --holder    priority -> --priority    search -> --word <text>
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
    var tags = std.mem.tokenizeScalar(u8, f.tag, ',');
    while (tags.next()) |t| try a.appendSlice(arena, &.{ "--tag", std.mem.trim(u8, t, " ") });
    if (f.arc.len != 0) try a.appendSlice(arena, &.{ "--arc", f.arc });
    if (f.holder.len != 0) try a.appendSlice(arena, &.{ "--holder", f.holder });
    if (f.priority.len != 0) try a.appendSlice(arena, &.{ "--priority", f.priority });
    if (f.search.len != 0) try a.appendSlice(arena, &.{ "--word", f.search });
    return a.items;
}

/// The columns, left to right. Widths are cells; a pixel host scales them.
pub const columns = [_]prism.Column{
    .{ .title = "Id", .width = 10 },
    .{ .title = "State", .width = 9 },
    .{ .title = "Pri", .width = 5 },
    .{ .title = "Eff", .width = 5 },
    .{ .title = "Title", .width = 46 },
    .{ .title = "Tags", .width = 20 },
};

/// The effective-rank cell, as `trk list` shows it: `N^` when a stronger
/// waiter lifted it, `unset` when stored unset and not lifted, else `N`.
pub fn effText(arena: Allocator, t: Task) ![]const u8 {
    if (t.lifted()) return std.fmt.allocPrint(arena, "{d}^", .{t.effective_priority});
    if (t.priority == null) return "unset";
    return std.fmt.allocPrint(arena, "{d}", .{t.effective_priority});
}

fn priText(arena: Allocator, t: Task) ![]const u8 {
    const p = t.priority orelse return "unset";
    return std.fmt.allocPrint(arena, "{d}", .{p});
}

/// An open decision shows as `decision` (its state is `open`, its nature is not
/// work `next` would hand out).
fn stateText(t: Task) []const u8 {
    if (t.decision and std.mem.eql(u8, t.state, "open")) return "decision";
    return t.state;
}

fn joinTags(arena: Allocator, tags: []const []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (tags, 0..) |tg, i| {
        if (i != 0) try b.append(arena, ' ');
        try b.append(arena, '#');
        try b.appendSlice(arena, tg);
    }
    return b.items;
}

const firstLine = struct {
    fn of(s: []const u8) []const u8 {
        const t = std.mem.trim(u8, s, " \t\r\n");
        const end = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
        return t[0..end];
    }
}.of;

pub const View = struct {
    gpa: Allocator,
    store: *const data.Data,

    /// Backs the table's rows/items and the per-row id list; reset on refresh.
    rows_arena: std.heap.ArenaAllocator,
    ids: []const []const u8 = &.{},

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
    count_buf: [24]u8 = undefined,
    info_buf: [96]u8 = undefined,
    msg_buf: [200]u8 = undefined,

    dock_kids: [3]*prism.Control,
    dock: prism.DockPanel,
    focus_kids: [8]*prism.Control,

    /// Last dispatch, for the status line and tests: the verb and its flags.
    last_argv: std.ArrayList(u8) = .empty,
    /// Set while the filter controls are being changed by code, not the user.
    quiet: bool = false,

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
            .rows_arena = std.heap.ArenaAllocator.init(gpa),
            .state_cb = prism.ComboBox.initNamed("state", &state_labels),
            .order_cb = prism.ComboBox.initNamed("order", &Order.labels),
            .tag_in = prism.TextInput.init(),
            .arc_in = prism.TextInput.init(),
            .holder_in = prism.TextInput.init(),
            .priority_in = prism.TextInput.init(),
            .search_in = prism.TextInput.init(),
            .labels = .{
                prism.TextBlock.init("state"), prism.TextBlock.init("order"), prism.TextBlock.init("tag"),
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
        };
        errdefer v.rows_arena.deinit();
        errdefer v.last_argv.deinit(gpa);
        v.state_cb.on_change = onCombo;
        v.order_cb.on_change = onCombo;
        v.state_cb.control.ctx = v;
        v.order_cb.control.ctx = v;
        inline for (.{ &v.tag_in, &v.arc_in, &v.holder_in, &v.priority_in, &v.search_in }) |ti| {
            ti.on_change = onText;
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
        v.form = prism.Grid.init(&form_cols, &form_rows, &v.form_kids, &form_place);

        v.table = try prism.TableView.init(v.rows_arena.allocator(), &columns, &.{});
        v.status = prism.StatusBar.initWidths(&v.panes, &.{ 12, 40 });
        v.dock_kids = .{ &v.form.control, &v.status.control, &v.table.control };
        v.dock = prism.DockPanel.init(&v.dock_kids);
        v.dock.docks = &.{ .top, .bottom, .top };
        v.focus_kids = .{
            &v.state_cb.control, &v.order_cb.control, &v.tag_in.control, &v.arc_in.control,
            &v.holder_in.control, &v.priority_in.control, &v.search_in.control, &v.table.control,
        };
        try v.refresh();
        return v;
    }

    pub fn destroy(self: *View) void {
        self.last_argv.deinit(self.gpa);
        self.rows_arena.deinit();
        self.gpa.destroy(self);
    }

    pub fn root(self: *View) *prism.Control {
        return &self.dock.control;
    }

    /// Tab order: the filters, then the table.
    pub fn focusOrder(self: *View) []const *prism.Control {
        return &self.focus_kids;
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

    /// The full id of the row under the cursor (what the detail pane shows),
    /// or null on an empty table. Valid until the next `refresh`.
    pub fn selectedId(self: *const View) ?[]const u8 {
        if (self.ids.len == 0) return null;
        const d = self.table.sortedRow(self.table.row_cursor).index();
        return if (d < self.ids.len) self.ids[d] else null;
    }

    /// Re-dispatch with the current filters and replace the rows. The cursor
    /// stays on the same task when it is still listed.
    pub fn refresh(self: *View) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const f = self.filters();
        const extra = try buildArgs(sa, f);
        const verb = if (f.order == .list) "list" else "next";

        self.last_argv.clearRetainingCapacity();
        try self.last_argv.print(self.gpa, "{s} --json", .{verb});
        for (extra) |a| try self.last_argv.print(self.gpa, " {s}", .{a});

        // The cursor's task, kept across the arena reset.
        const keep = if (self.selectedId()) |id| try sa.dupe(u8, id) else null;

        var reply = try self.store.decode([]const Task, verb, extra);
        defer reply.deinit();

        _ = self.rows_arena.reset(.retain_capacity);
        const ra = self.rows_arena.allocator();
        const tasks: []const Task = reply.value() orelse &.{};
        const rows = try ra.alloc([]const []const u8, tasks.len);
        const ids = try ra.alloc([]const u8, tasks.len);
        var cursor: ?usize = null;
        for (tasks, 0..) |t, i| {
            const cells = try ra.alloc([]const u8, columns.len);
            cells[0] = try ra.dupe(u8, t.short);
            cells[1] = try ra.dupe(u8, stateText(t));
            cells[2] = try priText(ra, t);
            cells[3] = try effText(ra, t);
            cells[4] = try ra.dupe(u8, t.title);
            cells[5] = try joinTags(ra, t.tags);
            rows[i] = cells;
            ids[i] = try ra.dupe(u8, t.id);
            if (keep) |k| if (std.mem.eql(u8, k, t.id)) {
                cursor = i;
            };
        }
        self.ids = ids;
        try self.table.setRows(&columns, rows);
        if (cursor) |c| self.table.setRowCursor(.at(c));

        // The status bar: counts, what is shown, and the first line of any
        // refusal or load warning. Kept to one short line each.
        const count = std.fmt.bufPrint(&self.count_buf, "{d} rows", .{tasks.len}) catch "";
        const info = if (f.order == .list)
            std.fmt.bufPrint(&self.info_buf, "list, state {s}", .{state_labels[@min(f.state, state_labels.len - 1)]}) catch ""
        else
            std.fmt.bufPrint(&self.info_buf, "next (decisions not listed)", .{}) catch "";
        const msg_src = if (reply.refusal()) |r| firstLine(r) else firstLine(reply.warnings);
        const n = @min(msg_src.len, self.msg_buf.len);
        @memcpy(self.msg_buf[0..n], msg_src[0..n]);
        self.panes = .{ count, info, self.msg_buf[0..n] };
        self.status.control.invalidate(.visual);
    }

    fn onCombo(c: *prism.Control, _: usize, ctx: ?*anyopaque) void {
        _ = c;
        const v: *View = @ptrCast(@alignCast(ctx.?));
        if (!v.quiet) v.refresh() catch {};
    }

    fn onText(c: *prism.Control, _: []const u8, ctx: ?*anyopaque) void {
        _ = c;
        const v: *View = @ptrCast(@alignCast(ctx.?));
        if (!v.quiet) v.refresh() catch {};
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn dumpSurface(s: *const prism.Surface) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer w.deinit();
    try s.dumpPlain(&w.writer);
    return w.toOwnedSlice();
}

fn typeInto(ti: *prism.TextInput, text: []const u8) void {
    for (text) |ch| _ = ti.control.on_key.?(&ti.control, ch);
}

/// Render `v` into an `w`x`h` cell surface; caller frees the returned dump.
fn render(v: *View, w: u16, h: u16) ![]u8 {
    var surface = try prism.Surface.init(testing.allocator, w, h);
    defer surface.deinit(testing.allocator);
    var sched = prism.Scheduler.init(v.root());
    _ = sched.frame(&surface, .{ .x = 0, .y = 0, .w = w, .h = h });
    return dumpSurface(&surface);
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
        "--no-body --kind task,decision --state blocked --tag gui --tag x --arc 01AAAAAAA --holder me --priority 1..3 --word hello world",
        try joined(a, try buildArgs(a, .{ .state = 2, .tag = "gui, x", .arc = "01AAAAAAA", .holder = "me", .priority = "1..3", .search = "hello world" })),
    );
    try testing.expectEqualStrings("--no-body --kind task,decision --all", try joined(a, try buildArgs(a, .{ .state = 8 })));
    try testing.expectEqualStrings("--no-body --kind task,decision", try joined(a, try buildArgs(a, .{ .state = 1 })));
    // next: no --state (it is open work by definition), and no decisions kind.
    try testing.expectEqualStrings("--no-body --kind task --tag gui", try joined(a, try buildArgs(a, .{ .order = .next, .state = 5, .tag = "gui" })));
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
    try testing.expect(std.mem.indexOf(u8, dump, "Id") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "Title") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "01AAAAAAB") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "First task") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "#gui #x") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "decision") != null); // the open decision's state cell
    try testing.expect(std.mem.indexOf(u8, dump, "A decision") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "Arc root") == null);
    try testing.expect(std.mem.indexOf(u8, dump, "Finished") == null);
    try testing.expect(std.mem.indexOf(u8, dump, "3 rows") != null);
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
    try testing.expectEqualStrings("unset", rows[2][2]);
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
    try testing.expectEqualStrings(data.fx.b, v.selectedId().?);

    v.tag_in.setText(""); // silent load: no callback, so refresh by hand
    try v.refresh();
    typeInto(&v.search_in, "Second");
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state open --word Second", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.c, v.selectedId().?);

    // The order combo: next lists only what is ready (C; B waits on it, decisions are withheld).
    v.search_in.setText("");
    v.order_cb.setIndex(1);
    try testing.expectEqualStrings("next --json --no-body --kind task", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.c, v.selectedId().?);
    const dump = try render(v, 100, 20);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.indexOf(u8, dump, "next (decisions not listed)") != null);

    // The state combo (list order): done work.
    v.order_cb.setIndex(0);
    v.state_cb.setIndex(5); // done
    try testing.expectEqualStrings("list --json --no-body --kind task,decision --state done", v.last_argv.items);
    try testing.expectEqual(@as(usize, 1), v.rowCount());
    try testing.expectEqualStrings(data.fx.done, v.selectedId().?);
}

test "the cursor drives selectedId and survives a refresh" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try View.create(testing.allocator, &store);
    defer v.destroy();
    // list order: B, C (rank 3), decision unset... C has rank 3 so it leads.
    const first = v.selectedId().?;
    _ = v.table.control.on_key.?(&v.table.control, prism.KeySentinel.down);
    const second = v.selectedId().?;
    try testing.expect(!std.mem.eql(u8, first, second));
    const keep = try testing.allocator.dupe(u8, second);
    defer testing.allocator.free(keep);
    try v.refresh();
    try testing.expectEqualStrings(keep, v.selectedId().?);
}

test "a refusal and load warnings go to the status bar, not the table" {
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
        try testing.expect(std.mem.indexOf(u8, dump, "malformed") != null);
        // Not in the table region: the status bar is the last row.
        const last = std.mem.lastIndexOf(u8, dump[0 .. dump.len - 1], "\n").?;
        try testing.expect(std.mem.indexOf(u8, dump[last..], "malformed") != null);
    }

    typeInto(&v.priority_in, "bogus");
    try testing.expectEqual(@as(usize, 0), v.rowCount());
    try testing.expect(v.selectedId() == null);
    const dump = try render(v, 100, 20);
    defer testing.allocator.free(dump);
    try testing.expect(std.mem.indexOf(u8, dump, "0 rows") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "priority") != null); // the refusal's first line
}
