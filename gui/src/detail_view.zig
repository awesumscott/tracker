// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The detail pane: `show --json` of one task under the list. The list and the
//! pane are two halves of a vertical `SplitView` (draggable; a sash window
//! natively), and the pane's body and edges are two halves of another; the
//! pane's regions are (all layout-only, so a native build realizes only the
//! leaves):
//!
//!   meta     a word-wrapped `TextBlock` (a STATIC label natively): id, title,
//!            state, holder, rank, tags, and for a decision its ruling provenance.
//!   body     `BodyView`: the task body, word-wrapped and scrollable. prism's
//!            `ScrollViewer` measures its child unbounded, so a wrapped
//!            `TextBlock` inside one never wraps; the body therefore draws and
//!            scrolls itself in the cell face and maps to a read-only multi-line
//!            EDIT natively (which wraps and scrolls on its own).
//!   edges    a `List` (a LISTBOX natively) in a `ScrollViewer`: prereqs,
//!            dependents, arcs, provenance, cites, doc refs. Enter on one that names
//!            a task navigates there.
//!
//! The pane follows the list: `sync` re-shows when the list's selection moved, and
//! the list's refresh hook re-shows (data may have changed) or follows a selection
//! the refresh moved. A compacted id shows its tombstone record.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const data = @import("data.zig");
const list_view = @import("list_view.zig");
const tracker = @import("tracker");
const trk_cli = @import("trk_cli");
const DoubleArena = @import("double_arena.zig").DoubleArena;

// ---------------------------------------------------------------- body view

/// A read-only, word-wrapped, scrollable text region.
pub const BodyView = struct {
    control: prism.Control,
    gpa: Allocator,
    text: []const u8 = "",
    /// The same text with CRLF line ends, for the native EDIT.
    native: []const u8 = "",
    /// First visible wrapped line.
    scroll: usize = 0,
    /// Wrapped lines as byte ranges into `text`, for the width in `wrapped_w`.
    lines: std.ArrayList([2]usize) = .empty,
    wrapped_w: u16 = 0,
    wrapped_h: u16 = 0,
    wrapped_text: []const u8 = "",
    bar: bool = false,
    view_h: u16 = 1,

    const vtable = prism.Control.VTable{
        .measure = measureFn,
        .arrange = arrangeFn,
        .render = renderFn,
        .children = childrenFn,
        .native = .{ .widget = widgetFn },
    };

    pub fn init(gpa: Allocator) BodyView {
        return .{ .control = .{ .vtable = &vtable, .role = .region, .on_keystroke = onKeystroke }, .gpa = gpa };
    }

    pub fn deinit(self: *BodyView) void {
        self.lines.deinit(self.gpa);
    }

    /// Replace the text (caller-owned, must outlive the next `setText`). The scroll offset is kept
    /// (clamped at draw), so a refresh of the same task does not jump back to the top.
    pub fn setText(self: *BodyView, text: []const u8, native: []const u8) void {
        self.text = text;
        self.native = native;
        self.wrapped_w = 0; // the cache key is the width, so force a re-wrap
        self.control.invalidate(.visual);
    }

    fn widgetFn(c: *const prism.Control) prism.NativeWidget {
        const self: *const BodyView = @fieldParentPtr("control", c);
        return .{ .text = self.native, .payload = .{ .textarea = .{ .read_only = true } } };
    }

    fn arrangeFn(_: *prism.Control, _: prism.Rect) void {}

    fn childrenFn(_: *const prism.Control) []const *prism.Control {
        return &.{};
    }

    fn measureFn(_: *prism.Control, avail: prism.Size, _: prism.LayoutContext) prism.Size {
        return .{ .w = avail.w, .h = @min(avail.h, 3) };
    }

    /// Wrap to `w` x `h`, reserving the right column for the scrollbar when the text overflows.
    fn layout(self: *BodyView, w: u16, h: u16) void {
        if (self.wrapped_w == w and self.wrapped_h == h and self.wrapped_text.ptr == self.text.ptr and self.wrapped_text.len == self.text.len) return;
        self.bar = false;
        wrapInto(self.gpa, &self.lines, self.text, w) catch self.lines.clearRetainingCapacity();
        if (self.lines.items.len > h and w > 1) {
            self.bar = true;
            wrapInto(self.gpa, &self.lines, self.text, w - 1) catch self.lines.clearRetainingCapacity();
        }
        self.wrapped_w = w;
        self.wrapped_h = h;
        self.wrapped_text = self.text;
        self.view_h = @max(h, 1);
        self.scroll = @min(self.scroll, self.maxScroll());
    }

    fn maxScroll(self: *const BodyView) usize {
        return self.lines.items.len -| self.view_h;
    }

    fn renderFn(c: *const prism.Control, s: *prism.Surface) void {
        const self: *BodyView = @constCast(@fieldParentPtr("control", c));
        const r = c.rect;
        if (r.w == 0 or r.h == 0) return;
        self.layout(r.w, r.h);
        const fg = s.theme.color(.fg);
        const text_end = if (self.bar) r.x +| r.w -| 1 else r.x +| r.w;
        var row: u16 = 0;
        while (row < r.h) : (row += 1) {
            const i = self.scroll + row;
            if (i >= self.lines.items.len) break;
            const l = self.lines.items[i];
            _ = prism.drawText(s, r.x, r.y +| row, text_end, self.text[l[0]..l[1]], fg);
        }
        if (self.bar) {
            const n = self.lines.items.len;
            const h: usize = r.h;
            const thumb = @max(1, h * h / n);
            const max = self.maxScroll();
            const top = if (max == 0) 0 else (h - thumb) * self.scroll / max;
            const col = if (c.focused) s.theme.color(.accent) else fg;
            const x = r.x +| r.w -| 1;
            for (0..h) |k| {
                const on = k >= top and k < top + thumb;
                s.putCluster(x, r.y +| @as(u16, @intCast(k)), if (on) "\u{2588}" else "\u{2502}", 1, col, .default);
            }
        }
    }

    fn scrollTo(self: *BodyView, to: usize) bool {
        const t = @min(to, self.maxScroll());
        if (t == self.scroll) return false;
        self.scroll = t;
        self.control.invalidate(.visual);
        return true;
    }

    /// Up/Down/PgUp/PgDn/Home/End scroll (`isStep`: Shift is allowed, Ctrl or Alt is not). Up at the top and
    /// Down at the bottom decline, so the host's arrow routing moves focus off the body instead of trapping it.
    fn onKeystroke(c: *prism.Control, ks: prism.Keystroke) bool {
        const self: *BodyView = @fieldParentPtr("control", c);
        const page = @max(self.view_h, 2) - 1;
        if (isStep(ks, .arrow_up)) return self.scrollTo(self.scroll -| 1);
        if (isStep(ks, .arrow_down)) return self.scrollTo(self.scroll + 1);
        if (isStep(ks, .page_up)) return self.scrollTo(self.scroll -| page) or self.scroll != 0;
        if (isStep(ks, .page_down)) return self.scrollTo(self.scroll + page) or self.scroll != self.maxScroll();
        if (isStep(ks, .home)) return self.scrollTo(0);
        if (isStep(ks, .end)) return self.scrollTo(self.maxScroll());
        return false;
    }
};

/// `ks` is `key` as a row step: the chord with neither Ctrl nor Alt held (Shift may be), the rule prism's row
/// controls (List, TableView, TreeView) step their cursor by. The pane's own keys and the wrappers that decline
/// a step at a list's end read keys this way, so they agree with the control they wrap.
pub fn isStep(ks: prism.Keystroke, key: prism.Key) bool {
    return switch (ks) {
        .text => false,
        .chord => |c| c.key == key and !c.mods.ctrl and !c.mods.alt,
    };
}

/// Greedy word wrap of `text` to `w` display columns into `out` as `[start, end)` byte ranges.
/// Breaks at whitespace, hard-breaks a word longer than `w`, and `\n` always breaks.
pub fn wrapInto(gpa: Allocator, out: *std.ArrayList([2]usize), text: []const u8, w: u16) Allocator.Error!void {
    out.clearRetainingCapacity();
    var pos: usize = 0;
    while (true) {
        const nl = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        const end = if (nl > pos and text[nl - 1] == '\r') nl - 1 else nl;
        try wrapPara(gpa, out, text, pos, end, w);
        if (nl >= text.len) break;
        pos = nl + 1;
    }
}

fn wrapPara(gpa: Allocator, out: *std.ArrayList([2]usize), text: []const u8, start: usize, end: usize, w: u16) Allocator.Error!void {
    if (start == end or w == 0) return out.append(gpa, .{ start, end });
    var it = prism.unicode.GraphemeIterator.init(text[start..end]);
    var g = start;
    var line_start = start;
    var cur_w: u16 = 0;
    var brk: ?[2]usize = null; // the last whitespace run in this line: [its start, where the next line begins]
    var prev_space = false;
    var have_word = false;
    while (it.next()) |cl| {
        const at = g;
        g += cl.bytes.len;
        const cw: u16 = @intCast(cl.width);
        const sp = cl.bytes.len == 1 and (cl.bytes[0] == ' ' or cl.bytes[0] == '\t');
        if (!sp and cur_w +| cw > w and cur_w > 0) {
            if (brk) |b| {
                try out.append(gpa, .{ line_start, b[0] });
                line_start = b[1];
            } else {
                try out.append(gpa, .{ line_start, at });
                line_start = at;
            }
            brk = null;
            cur_w = prism.unicode.displayWidth(text[line_start..at]);
            have_word = cur_w > 0;
        }
        if (sp) {
            if (have_word) {
                if (prev_space) brk.?[1] = g else brk = .{ at, g };
            }
            cur_w +|= 1;
        } else {
            have_word = true;
            cur_w +|= cw;
        }
        prev_space = sp;
    }
    try out.append(gpa, .{ line_start, end });
}

// ---------------------------------------------------------------- content

/// One row of the edges list: its text, and the task it navigates to (if any).
const Entry = struct { text: []const u8, id: ?[]const u8 = null };

/// What the three regions show for one reply.
const Content = struct {
    meta: []const u8,
    body: []const u8,
    native_body: []const u8,
    items: []const []const u8,
    nav: []const ?[]const u8,
};

const label_w = 11;

fn looksLikeId(s: []const u8) bool {
    _ = tracker.ulid.parse(s) catch return false;
    return true;
}

/// The leading `min_short_mint` characters of `id`: a display PREFIX, not the task's short id
/// (that is a frozen, persisted field the replies carry where it is known; an edge entry has only
/// the full id, and the prefix is what `trk` mints for a short).
fn idPrefix(id: []const u8) []const u8 {
    return id[0..@min(id.len, trk_cli.min_short_mint)];
}

fn crlf(a: Allocator, s: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (ch == '\r') continue;
        if (ch == '\n') try b.append(a, '\r');
        try b.append(a, ch);
    }
    return b.items;
}

const Builder = struct {
    a: Allocator,
    entries: std.ArrayList(Entry) = .empty,

    fn add(self: *Builder, label: []const u8, comptime fmt: []const u8, args: anytype, id: ?[]const u8) !void {
        const body = try self.a.print(fmt, args);
        const text = try self.a.print("{s: <" ++ std.fmt.comptimePrint("{d}", .{label_w}) ++ "}{s}", .{ label, body });
        // Everything here outlives the decoded reply, which is freed when `show` returns.
        try self.entries.append(self.a, .{ .text = text, .id = if (id) |x| try self.a.dupe(u8, x) else null });
    }

    fn refs(self: *Builder, label: []const u8, list: []const data.Ref, with_seq: bool) !void {
        for (list) |r| {
            if (with_seq and r.seq != null) {
                try self.add(label, "{s} [{s}] {s}  #{d}", .{ r.short, r.state, r.title, r.seq.? }, r.id);
            } else {
                try self.add(label, "{s} [{s}] {s}", .{ r.short, r.state, r.title }, r.id);
            }
        }
    }

    fn ids(self: *Builder, label: []const u8, list: []const []const u8) !void {
        for (list) |id| try self.add(label, "{s}", .{idPrefix(id)}, id);
    }

    fn cites(self: *Builder, list: []const []const u8) !void {
        for (list) |c| {
            if (looksLikeId(c)) try self.add("cites", "{s}", .{idPrefix(c)}, c) else try self.add("cites", "{s}", .{c}, null);
        }
    }

    fn finish(self: *Builder, meta: []const u8, body_in: []const u8) !Content {
        if (self.entries.items.len == 0) try self.entries.append(self.a, .{ .text = "(no edges)" });
        const items = try self.a.alloc([]const u8, self.entries.items.len);
        const nav = try self.a.alloc(?[]const u8, self.entries.items.len);
        for (self.entries.items, 0..) |e, i| {
            items[i] = e.text;
            nav[i] = e.id;
        }
        const body = try self.a.dupe(u8, std.mem.trimEnd(u8, body_in, "\r\n"));
        return .{ .meta = meta, .body = body, .native_body = try crlf(self.a, body), .items = items, .nav = nav };
    }
};

fn docRefs(b: *Builder, refs: []const std.json.Value) !void {
    for (refs) |v| {
        const doc = if (v == .object) (if (v.object.get("doc_id")) |d| (if (d == .string) d.string else null) else null) else null;
        const d = doc orelse {
            try b.add("doc", "(unreadable reference)", .{}, null);
            continue;
        };
        const sec = if (v.object.get("section_id")) |x| (if (x == .string) x.string else null) else null;
        const path = if (v.object.get("path")) |x| (if (x == .string) x.string else null) else null;
        if (sec) |s| try b.add("doc", "{s}#{s}", .{ d, s }, null) else try b.add("doc", "{s}", .{d}, null);
        if (path) |p| try b.add("", "  {s}", .{p}, null);
    }
}

fn taskContent(a: Allocator, t: data.Task) !Content {
    var b: Builder = .{ .a = a };
    try b.refs("needs", t.prereqs.items, false);
    try b.refs("needed by", t.dependents.items, false);
    try b.refs("arc", t.arcs.items, true);
    try b.ids("raises", t.raises.items);
    try b.ids("raised by", t.raised_by.items);
    try b.cites(t.cites.items);
    try docRefs(&b, t.docrefs);

    var m: std.ArrayList(u8) = .empty;
    try m.print(a, "{s}  {s}\n{s}", .{ t.short, t.title, t.state });
    if (t.decision) try m.appendSlice(a, "  decision");
    if (t.arc) try m.appendSlice(a, "  arc");
    if (t.holder) |h| try m.print(a, "  holder {s}", .{h});
    try m.print(a, "  pri {s}  eff {s}", .{ try list_view.priText(a, t), try list_view.effText(a, t) });
    if (t.tags.len != 0) try m.print(a, "  {s}", .{try list_view.joinTags(a, t.tags)});
    if (t.decision) {
        if (std.mem.eql(u8, t.state, "open")) {
            try m.appendSlice(a, "\nawaiting a ruling");
        } else if (std.mem.eql(u8, t.state, "done") or std.mem.eql(u8, t.state, "archived")) { // what show --json emits ruled_by/cites for
            try m.print(a, "\nruled by {s}", .{t.ruled_by orelse "(not recorded)"});
        }
    }
    const bad = t.prereqs.skipped + t.dependents.skipped + t.arcs.skipped + t.raises.skipped + t.raised_by.skipped + t.cites.skipped;
    if (bad != 0) try m.print(a, "\n(+{d} undecodable edges)", .{bad});
    return b.finish(m.items, if (t.body.len == 0) "(no body)" else t.body);
}

fn tombstoneContent(a: Allocator, t: data.Tombstone) !Content {
    var b: Builder = .{ .a = a };
    try b.ids("arc", t.arcs.items);
    try b.cites(t.cites.items);
    var m: std.ArrayList(u8) = .empty;
    try m.print(a, "{s}  {s}\ncompacted (was {s})", .{ t.short orelse idPrefix(t.id), t.title, t.was });
    if (t.decision) {
        try m.appendSlice(a, "  decision");
        if (std.mem.eql(u8, t.was, "done") or std.mem.eql(u8, t.was, "archived")) try m.print(a, "\nruled by {s}", .{t.ruled_by orelse "(not recorded)"});
    }
    const bad = t.arcs.skipped + t.cites.skipped;
    if (bad != 0) try m.print(a, "\n(+{d} undecodable edges)", .{bad});
    const body = t.body orelse try a.print("(no body recorded) This task was compacted out of the store; the tombstone index kept this record: {s}", .{t.src});
    return b.finish(m.items, body);
}

fn refusedContent(a: Allocator, id: []const u8, msg: []const u8) !Content {
    var b: Builder = .{ .a = a };
    return b.finish(try a.print("{s}\ncould not show this task", .{idPrefix(id)}), msg);
}

// ---------------------------------------------------------------- the pane

pub const Detail = struct {
    /// Tab order: the list's own, then the body, then the edges.
    pub const focus_len = list_view.View.focus_len + 2;
    pub const body_idx = list_view.View.focus_len;
    pub const edges_idx = list_view.View.focus_len + 1;

    gpa: Allocator,
    store: *const data.Data,
    list: *list_view.View,

    /// Double-buffered, like the list's rows: a show builds into the back arena and swaps on success.
    arenas: DoubleArena,
    /// The task the pane shows (full id), and the list selection it last followed.
    shown_id: ?[]u8 = null,
    list_sel: ?[]u8 = null,
    nav: []const ?[]const u8 = &.{},
    /// How many times content was installed (tests watch it to see a refresh re-show).
    shows: usize = 0,
    /// Follow the list's selection (sync, and after a refresh). Off while another view (the arc tree)
    /// drives the pane: it then only re-shows what it already shows.
    follow_list: bool = true,
    /// Test hook: `show` fails with this.
    fail_show: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {},
    /// The current meta text without a refresh-failure note, and the note-bearing copy (gpa-owned)
    /// the TextBlock points at while a re-show of the same task is failing.
    meta_base: []const u8 = "",
    meta_buf: ?[]u8 = null,
    edges_key: *const fn (*prism.Control, prism.Keystroke) bool = undefined,

    meta: prism.TextBlock,
    body: BodyView,
    edges: prism.List,
    edges_sv: prism.ScrollViewer,
    /// body over edges, draggable (a SplitView: native sash window / terminal divider).
    body_split: prism.SplitView,
    grid: prism.Grid,
    grid_kids: [2]*prism.Control,
    /// the list over the detail pane, draggable.
    outer: prism.SplitView,
    focus_all: [focus_len]*prism.Control,
    table_key: *const fn (*prism.Control, prism.Keystroke) bool,

    const grid_cols = [_]prism.Track{.{ .star = 1 }};
    const grid_rows = [_]prism.Track{ .auto, .{ .star = 1 } };
    const grid_place = [_]prism.GridPos{ .{ .row = 0 }, .{ .row = 1 } };
    /// Initial splits (fractions given to the first pane) and per-pane floors in layout units (rows), so a
    /// drag or a small window never collapses a pane: the edges start about a quarter of the body column,
    /// the list about half the screen.
    pub const body_ratio: f32 = 0.72;
    pub const body_min_rows: u16 = 3;
    pub const outer_ratio: f32 = 0.5;
    pub const outer_min_rows: u16 = 6;

    /// Test seam: seeds `fail_show` so the first `sync` inside `create` fails.
    pub var test_create_fail_show: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {};

    pub fn create(gpa: Allocator, store: *const data.Data, list: *list_view.View) !*Detail {
        const d = try gpa.create(Detail);
        errdefer gpa.destroy(d);
        d.* = .{
            .gpa = gpa,
            .store = store,
            .list = list,
            .arenas = DoubleArena.init(gpa),
            .meta = prism.TextBlock.init(""),
            .body = BodyView.init(gpa),
            .edges = undefined,
            .edges_sv = undefined,
            .body_split = undefined,
            .grid = undefined,
            .grid_kids = undefined,
            .outer = undefined,
            .focus_all = undefined,
            .table_key = list.table.control.on_keystroke.?,
            .fail_show = if (builtin.is_test) test_create_fail_show else {},
        };
        d.meta.wrap = true;
        d.edges = blk: {
            errdefer {
                d.arenas.deinit();
                d.body.deinit();
            }
            break :blk try prism.List.init(d.arenas.frontAllocator(), &.{});
        };
        d.edges.control.ctx = d;
        d.edges.on_confirm = onConfirm;
        d.edges_key = d.edges.control.on_keystroke.?;
        d.edges.control.on_keystroke = edgesKey;
        d.edges_sv = prism.ScrollViewer.init(gpa, &d.edges.control);
        d.edges_sv.show_scrollbar = true;
        d.edges.follow_sv = &d.edges_sv;
        errdefer d.freeOwned(); // everything allocated from here on, including what a failed first `sync` left

        d.body_split = prism.SplitView.init(&d.body.control, &d.edges_sv.control);
        d.body_split.orientation = .vertical;
        d.body_split.ratio = body_ratio;
        d.body_split.min_pane = body_min_rows;
        d.grid_kids = .{ &d.meta.control, &d.body_split.control };
        d.grid = try prism.Grid.init(&grid_cols, &grid_rows, &d.grid_kids, &grid_place);
        d.outer = prism.SplitView.init(list.root(), &d.grid.control);
        d.outer.orientation = .vertical;
        d.outer.ratio = outer_ratio;
        d.outer.min_pane = outer_min_rows;
        // A keyboard nudge is exactly one row (cell projection), not a fraction of the ratio.
        d.outer.step_cells = 1;
        d.body_split.step_cells = 1;

        // Tab order: the list's own, then the body, then the edges.
        d.focus_all[0..list_view.View.focus_len].* = list.focusOrder().*;
        d.focus_all[body_idx] = &d.body.control;
        d.focus_all[edges_idx] = &d.edges.control;
        list.ring = prism.FocusRing.init(&d.focus_all);

        // Follow the list: its cursor moves through the table's key handler, its rows through refresh.
        list.table.control.ctx = d;
        list.table.control.on_keystroke = tableKey;
        list.hooks.after_refresh = refreshed;
        list.hooks.after_ctx = d;
        errdefer d.unhook();

        try d.sync();
        return d;
    }

    /// Give the list back what `create` took over: its key handler, refresh hook and tab ring.
    fn unhook(self: *Detail) void {
        self.list.hooks.after_refresh = null;
        self.list.hooks.after_ctx = null;
        self.list.table.control.on_keystroke = self.table_key;
        self.list.table.control.ctx = null;
        self.list.ring.unlight(); // no stale focus cue on the controls the old ring named
        self.list.ring = prism.FocusRing.init(self.list.focusOrder());
    }

    pub fn destroy(self: *Detail) void {
        self.unhook();
        self.freeOwned();
        self.gpa.destroy(self);
    }

    /// Everything the pane owns, for `destroy` and for a failed `create`.
    fn freeOwned(self: *Detail) void {
        if (self.meta_buf) |m| self.gpa.free(m);
        self.edges_sv.deinit();
        self.body.deinit();
        self.arenas.deinit();
        if (self.shown_id) |s| self.gpa.free(s);
        if (self.list_sel) |s| self.gpa.free(s);
    }

    /// The whole screen: the list over the detail pane.
    pub fn root(self: *Detail) *prism.Control {
        return &self.outer.control;
    }

    /// Replace the region above the pane (the list) with `c`, which must contain it.
    pub fn setTop(self: *Detail, c: *prism.Control) void {
        self.outer.first = c;
        self.outer.control.invalidate(.measure);
    }

    /// The keyboard nudges for the two dividers. The SplitViews are not Tab stops (the ring indexes the
    /// panes by position), so without a mouse these are the only way to resize in a terminal. They are modified
    /// arrows, which prism's terminal decoder delivers as key edges (`Options.on_key_edge`, xterm `CSI 1 ; <m>
    /// A/B`, and the Windows console's key records through the same decoder), offered host-first so no focused
    /// control sees them: Ctrl+Up / Ctrl+Down move the list/detail divider, Ctrl+Alt+Up / Ctrl+Alt+Down the
    /// body/edges one. Each moves the divider exactly one row (`stepRows`), through the split's own key handler, so the `min_pane` floor holds. Not Alt+arrow
    /// (Windows Terminal's pane focus) or Alt+Shift (Windows' layout switch, WT's pane resize); Ctrl+Shift+arrow
    /// scrolls in WT and Konsole. Not delivered everywhere: VS Code's terminal binds Ctrl+Up/Down (scrollToPreviousCommand /
    /// scrollToNextCommand) unless removed; some Linux desktops and Intel graphics hotkeys take Ctrl+Alt+arrow; and on a Windows
    /// console it must be the LEFT Alt (prism's winKeySeq drops Right-Alt+Left-Ctrl as AltGr).
    pub const Nudge = enum { outer_up, outer_down, body_up, body_down };

    /// The nudge a key edge asks for, or null (any other key or modifier set, Shift and Meta included).
    pub fn nudgeOf(edge: prism.KeyEdge) ?Nudge {
        const m = edge.mods;
        if (m.shift or m.meta) return null;
        const up = switch (edge.key) {
            .arrow_up => true,
            .arrow_down => false,
            else => return null,
        };
        if (m.ctrl and !m.alt) return if (up) .outer_up else .outer_down;
        if (m.ctrl and m.alt) return if (up) .body_up else .body_down;
        return null;
    }

    /// `Options.on_key_edge`'s first look (via `Screen.hostEdge`): true when `edge` is one of the four nudges.
    /// The nudge runs on the `down` (a terminal's `up` is a synthetic echo of it); the `up` is consumed too.
    pub fn splitEdge(self: *Detail, edge: prism.KeyEdge) bool {
        const n = nudgeOf(edge) orelse return false;
        if (edge.action == .up) return true;
        const sv: *prism.SplitView, const grow_first: bool = switch (n) {
            .outer_up => .{ &self.outer, false },
            .outer_down => .{ &self.outer, true },
            .body_up => .{ &self.body_split, false },
            .body_down => .{ &self.body_split, true },
        };
        stepRows(sv, grow_first);
        return true;
    }

    /// Move a vertical SplitView's divider exactly one row (`grow_first`: down) through the split's own Up/Down
    /// handler, which `step_cells = 1` makes a one-cell move (prism `SplitView.nudge`) and which invalidates
    /// `.measure` itself, so a persistent scheduler re-measures both panes. A split with no pool, or too short
    /// for both floors, takes the key as a no-op that leaves the stored ratio alone (prism 01M9452AD).
    fn stepRows(sv: *prism.SplitView, grow_first: bool) void {
        _ = sv.control.keystroke(prism.Keystroke.key(if (grow_first) .arrow_down else .arrow_up));
    }

    /// Tab order, shared with `runApp` (the ring is `list.ring`, rebuilt over this).
    pub fn focusOrder(self: *Detail) *const [focus_len]*prism.Control {
        return &self.focus_all;
    }

    fn tableKey(c: *prism.Control, ks: prism.Keystroke) bool {
        const d: *Detail = @ptrCast(@alignCast(c.ctx.?));
        const handled = d.table_key(c, ks);
        d.sync() catch {};
        return handled;
    }

    /// The edges list leaves by arrow like the body: Up on its first row and Down on its last decline.
    fn edgesKey(c: *prism.Control, ks: prism.Keystroke) bool {
        const d: *Detail = @ptrCast(@alignCast(c.ctx.?));
        const sel = d.edges.selectedIndex() orelse 0;
        if (isStep(ks, .arrow_up) and sel == 0) return false;
        if (isStep(ks, .arrow_down) and sel + 1 >= d.edges.items.len) return false;
        return d.edges_key(c, ks);
    }

    /// The pane's refresh hook, which `create` installed on the list: what a host that takes the hook
    /// over (the `Screen`) must keep calling first.
    pub fn refreshChain(self: *Detail) list_view.AfterRefresh {
        return .{ .f = refreshed, .ctx = self };
    }

    fn refreshed(ctx: ?*anyopaque, store_changed: bool) void {
        const d: *Detail = @ptrCast(@alignCast(ctx.?));
        d.afterRefresh(store_changed) catch {};
    }

    fn onConfirm(c: *prism.Control, idx: usize, ctx: ?*anyopaque) void {
        _ = c;
        const d: *Detail = @ptrCast(@alignCast(ctx.?));
        // A confirm is input even when the selection does not move. Known scope limit: edges single-click,
        // body scroll and splitter drag are native gestures that still go unstamped.
        if (d.list.hooks.input) |f| f(d.list.hooks.ctx);
        const id = (if (idx < d.nav.len) d.nav[idx] else null) orelse return;
        d.navigate(id) catch {};
    }

    /// Follow the list's selection if it moved since the pane last looked. Cheap when it did not (an id
    /// compare), so a host may also call it from a tick to pick up a pointer-driven selection natively.
    pub fn sync(self: *Detail) !void {
        if (!self.follow_list) return;
        const cur = self.list.selectedId();
        if (sameId(data.idSlice(&cur), self.list_sel)) return;
        try self.follow(data.idSlice(&cur));
    }

    /// After the list refreshed: follow a selection the refresh moved; else, only when the store
    /// changed (not a filter edit, which cannot change the shown task), re-show the same task, or,
    /// with nothing shown and nothing selected, redraw the empty pane (which drops a stale
    /// "could not refresh" note left by a failed startup load).
    fn afterRefresh(self: *Detail, store_changed: bool) !void {
        if (!self.follow_list) {
            if (store_changed) if (self.shown_id) |id| try self.show(id);
            return;
        }
        const cur = self.list.selectedId();
        if (!sameId(data.idSlice(&cur), self.list_sel)) return self.follow(data.idSlice(&cur));
        if (!store_changed) return;
        if (self.shown_id) |id| try self.show(id) else if (data.idSlice(&cur) == null) try self.showNothing();
    }

    pub fn follow(self: *Detail, cur: ?[]const u8) !void {
        const keep = if (cur) |c| try self.gpa.dupe(u8, c) else null;
        // The selection is recorded even when showing it failed (a hard error), so `sync` does not
        // retry a full load every tick; the pane says why it is stale.
        const failed: ?anyerror = blk: {
            (if (keep) |k| self.show(k) else self.showNothing()) catch |e| break :blk e;
            break :blk null;
        };
        if (self.list_sel) |old| self.gpa.free(old);
        self.list_sel = keep;
        if (failed) |e| {
            self.noteFailure(@errorName(e)) catch {};
            return e;
        }
    }

    /// Show `id` in the pane and, when the list has it, move the list's cursor there.
    pub fn navigate(self: *Detail, id: []const u8) !void {
        const owned = try self.gpa.dupe(u8, id); // `id` may live in the arena `show` is about to recycle
        defer self.gpa.free(owned);
        try self.show(owned);
        if (self.list.selectId(owned)) {
            const keep = try self.gpa.dupe(u8, owned);
            if (self.list_sel) |old| self.gpa.free(old);
            self.list_sel = keep;
        }
    }

    fn sameId(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(u8, a.?, b.?);
    }

    /// Dispatch `show --json <id>` and replace the pane's content with it. A failure leaves the pane as it was.
    pub fn show(self: *Detail, id: []const u8) !void {
        if (builtin.is_test) if (self.fail_show) |e| return e;
        var reply = try self.store.showAny(id);
        defer reply.deinit();
        const new_id = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(new_id);
        const same = self.shown_id != null and std.mem.eql(u8, self.shown_id.?, id);

        const a = self.arenas.begin(&self.edges.alloc);
        errdefer self.arenas.abort();
        var content = blk: switch (reply.result) {
            .task => |p| try taskContent(a, p.value),
            .tombstone => |p| try tombstoneContent(a, p.value),
            .refused => |m| {
                if (same) { // keep what was good; say why it is stale
                    self.arenas.abort(); // nothing installs: the pane stays on the front
                    try self.noteFailure(m);
                    self.gpa.free(new_id);
                    return;
                }
                break :blk try refusedContent(a, id, m);
            },
        };
        if (reply.result != .refused) {
            const w = std.mem.trim(u8, reply.warnings, " \r\n");
            if (w.len != 0) content.meta = try a.print("{s}\n(warning: {s})", .{ content.meta, list_view.firstLine(w) });
        }
        try self.install(content, same, new_id);
    }

    /// A re-show of the task already on screen failed: leave its content, add the reason to the meta.
    pub fn noteFailure(self: *Detail, msg: []const u8) !void {
        const why = list_view.firstLine(msg);
        const m = try self.gpa.print("{s}\n(could not refresh: {s})", .{ self.meta_base, why });
        if (self.meta_buf) |old| self.gpa.free(old);
        self.meta_buf = m;
        self.meta.text.set(m);
        self.meta.control.invalidate(.measure);
    }

    fn showNothing(self: *Detail) !void {
        const a = self.arenas.begin(&self.edges.alloc);
        errdefer self.arenas.abort();
        var b: Builder = .{ .a = a };
        try self.install(try b.finish("(nothing selected)", ""), false, null);
    }

    /// Swap `content` (built into the back arena `begin` opened, with `edges.alloc` pointed at it)
    /// in. `same`: the same task as before, so the body scroll and the edge cursor stay where they were.
    fn install(self: *Detail, content: Content, same: bool, new_id: ?[]u8) !void {
        const keep_sel = self.edges.selectedIndex();
        try self.edges.setItems(content.items);

        self.meta.text.set(content.meta);
        self.meta_base = content.meta;
        if (self.meta_buf) |old| self.gpa.free(old);
        self.meta_buf = null;
        self.meta.control.invalidate(.measure);
        const keep_scroll = self.body.scroll;
        self.body.setText(content.body, content.native_body);
        self.body.scroll = if (same) keep_scroll else 0;
        self.nav = content.nav;
        self.edges.sel = .{ .local = if (same and keep_sel != null) @min(keep_sel.?, content.items.len - 1) else 0 }; // no confirm, no scroll-follow
        if (!same) self.edges_sv.setScroll(0, 0);
        self.edges.control.invalidate(.measure);

        self.arenas.commit();
        if (self.shown_id) |old| self.gpa.free(old);
        self.shown_id = new_id;
        self.shows += 1;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn render(d: *Detail, w: u16, h: u16) ![]u8 {
    return data.renderRoot(d.root(), w, h, false);
}

const has = data.has;
const writeVerbs = data.writeVerbs;

const KS = data.keys;

fn press(d: *Detail, ks: prism.Keystroke) void {
    _ = prism.routeLoopKey(null, .{ .f = list_view.View.hostKey, .ctx = d.list }, &d.list.ring, ks, false);
}

fn tabTo(d: *Detail, ctrl: *prism.Control) void {
    var guard: usize = 0;
    while (d.list.ring.focused().? != ctrl and guard < 20) : (guard += 1) press(d, KS.tab);
    std.debug.assert(d.list.ring.focused().? == ctrl);
}

test "wrapInto breaks at words, hard-breaks long words, and honours newlines" {
    var out: std.ArrayList([2]usize) = .empty;
    defer out.deinit(testing.allocator);
    const text = "alpha beta gamma\nlongwordlongword z";
    try wrapInto(testing.allocator, &out, text, 8);
    var got: [8][]const u8 = undefined;
    for (out.items, 0..) |l, i| got[i] = text[l[0]..l[1]];
    try testing.expectEqual(@as(usize, 6), out.items.len);
    try testing.expectEqualStrings("alpha", got[0]);
    try testing.expectEqualStrings("beta", got[1]);
    try testing.expectEqualStrings("gamma", got[2]);
    try testing.expectEqualStrings("longword", got[3]);
    try testing.expectEqualStrings("longword", got[4]);
    try testing.expectEqualStrings("z", got[5]);
    // An empty line stays a line.
    try wrapInto(testing.allocator, &out, "a\n\nb", 8);
    try testing.expectEqual(@as(usize, 3), out.items.len);
}

test "the pane shows the list selection, and follows it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();

    // List order is effective rank: C (3), B (needs C, unset), the decision. C is selected first.
    try testing.expectEqualStrings(data.fx.c, d.shown_id.?);
    {
        const dump = try render(d, 100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "01AAAAAAC  Second task"));
        try testing.expect(has(dump, "open  pri 3  eff 3"));
        try testing.expect(has(dump, "needed by  01AAAAAAB [open] First task"));
        try testing.expect(has(dump, "(no body)"));
    }

    // Down in the table moves the list's cursor and the pane follows it.
    tabTo(d, &d.list.table.control);
    press(d, KS.down);
    try testing.expectEqualStrings(data.fx.b, d.shown_id.?);
    {
        const dump = try render(d, 100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "01AAAAAAB  First task"));
        try testing.expect(has(dump, "open  pri -  eff unset"));
        try testing.expect(has(dump, "#gui #x"));
        try testing.expect(has(dump, "body of A"));
        try testing.expect(has(dump, "needs      01AAAAAAC [open] Second task"));
        try testing.expect(has(dump, "arc        01AAAAAAA [open] Arc root  #1"));
        try testing.expect(has(dump, "raises     01AAAAAAD"));
    }
    // The open decision says so, and lists who raised it.
    press(d, KS.down);
    try testing.expectEqualStrings(data.fx.dec, d.shown_id.?);
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "decision"));
    try testing.expect(has(dump, "awaiting a ruling"));
    try testing.expect(has(dump, "raised by  01AAAAAAB"));
}

test "a list refresh re-shows the selected task with its new data" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    const before = d.shows;
    try writeVerbs(&tmp, &.{&.{ "edit", "01AAAAAAC", "--append-body", "added later" }});
    try v.refresh(); // a filter-driven refresh cannot change the shown task: no re-show
    try testing.expectEqual(before, d.shows);
    try v.refreshLive(); // the store changed: re-show
    try testing.expect(d.shows > before);
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "added later"));
}

var confirm_stamps: usize = 0;
fn countConfirm(_: ?*anyopaque) void {
    confirm_stamps += 1;
}

test "after a startup failure, a recovered but empty list clears the pane's refresh note" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".tracker");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = "" });
    const store: data.Data = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .owned = false };
    data.test_load_failures = 1;
    defer data.test_load_failures = 0;
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    try testing.expect(v.startup_error != null);
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try d.noteFailure(@errorName(v.startup_error.?));
    {
        const dump = try render(d, 100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "could not refresh"));
    }
    try v.refreshLive(); // the store loads now: empty, and nothing is selected
    try testing.expectEqual(@as(usize, 0), v.rowCount());
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(!has(dump, "could not refresh"));
    try testing.expect(has(dump, "(nothing selected)"));
}

test "confirming an edge counts as input even when the list selection does not move" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    v.hooks.input = countConfirm;
    confirm_stamps = 0;
    tabTo(d, &d.edges.control);
    press(d, KS.enter); // C -> B (listed)
    const after_first = confirm_stamps;
    try testing.expect(after_first >= 1);
    press(d, KS.down);
    press(d, KS.enter); // B -> arc root (not listed: the cursor stays)
    try testing.expectEqualStrings(data.fx.b, &v.selectedId().?);
    try testing.expect(confirm_stamps > after_first + 0);
}

test "Tab reaches the edges, and Enter on an entry navigates to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try testing.expectEqualStrings(data.fx.c, d.shown_id.?);

    tabTo(d, &d.edges.control);
    // C's only edge is "needed by B" (the arc has no listed membership for C beyond its arc row).
    try testing.expectEqual(@as(?usize, 0), d.edges.selectedIndex());
    press(d, KS.enter);
    try testing.expectEqualStrings(data.fx.b, d.shown_id.?);
    // B is in the list, so the list cursor moved with it, and the pane did not snap back.
    try testing.expectEqualStrings(data.fx.b, &v.selectedId().?);
    try d.sync();
    try testing.expectEqualStrings(data.fx.b, d.shown_id.?);

    // B's edges: needs C, arc, raises. Down to the arc row and Enter: the arc root is not listed, so the
    // pane shows it and the list cursor stays.
    press(d, KS.down);
    press(d, KS.enter);
    try testing.expectEqualStrings(data.fx.arc, d.shown_id.?);
    try testing.expectEqualStrings(data.fx.b, &v.selectedId().?);
    {
        const dump = try render(d, 100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "01AAAAAAA  Arc root"));
    }
    // Moving the list selection takes the pane back.
    tabTo(d, &v.table.control);
    press(d, KS.down);
    try testing.expectEqualStrings(data.fx.dec, d.shown_id.?);
}

test "a ruled decision shows its ruling, who ruled, and what it cites" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    try writeVerbs(&tmp, &.{
        &.{ "rule", "01AAAAAAD", "Take option A, per the design.", "--by", "rec-bot", "--cites", "design.md#decisions" },
    });
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try d.show(data.fx.dec);
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "ruled by rec-bot"));
    try testing.expect(has(dump, "Take option A, per the design."));
    try testing.expect(has(dump, "cites      design.md#decisions"));
    try testing.expect(has(dump, "raised by  01AAAAAAB"));
}

test "a compacted id shows its tombstone record, not an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    try writeVerbs(&tmp, &.{ &.{ "state", "01AAAAAAE", "dropped" }, &.{"compact"} });
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try d.show(data.fx.done);
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "01AAAAAAE  Finished"));
    try testing.expect(has(dump, "compacted (was dropped)"));
    try testing.expect(has(dump, "finished work notes")); // the body compact recorded
    try testing.expect(!has(dump, "could not show"));
}

test "a refused id shows the refusal in the pane" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try d.show("01ZZZZ");
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "could not show this task"));
    try testing.expect(has(dump, "01ZZZZ"));
}

test "a long body wraps to the pane and scrolls with the keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..200) |i| try long.print(testing.allocator, "word{d} ", .{i});
    try writeVerbs(&tmp, &.{&.{ "edit", "01AAAAAAC", "--append-body", long.items }});
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();

    // 60 columns: 200 words (~1.7 KB) wrap onto ~30 rows, far past the pane's height.
    {
        const dump = try render(d, 60, 24);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "word0 word1"));
        try testing.expect(!has(dump, "word199"));
    }
    tabTo(d, &d.body.control);
    press(d, KS.end);
    const dump = try render(d, 60, 24);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "word199"));
    try testing.expect(!has(dump, "word0 "));
    press(d, KS.home);
    try testing.expectEqual(@as(usize, 0), d.body.scroll);
}

test "the body scrolls on plain and Shift steps only; Ctrl or Alt steps decline and leave the scroll" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..200) |i| try long.print(testing.allocator, "word{d} ", .{i});
    try writeVerbs(&tmp, &.{&.{ "edit", "01AAAAAAC", "--append-body", long.items }});
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    testing.allocator.free(try render(d, 60, 24)); // wraps the body past the pane's height
    const K = prism.Keystroke;
    const b = &d.body.control;

    try testing.expect(b.keystroke(K.key(.arrow_down)));
    try testing.expectEqual(@as(usize, 1), d.body.scroll);
    try testing.expect(b.keystroke(K.with(.arrow_down, .{ .shift = true })));
    try testing.expectEqual(@as(usize, 2), d.body.scroll);

    for ([_]prism.Mods{ .{ .ctrl = true }, .{ .alt = true }, .{ .ctrl = true, .shift = true } }) |m| {
        for ([_]prism.Key{ .arrow_up, .arrow_down, .page_up, .page_down, .home, .end }) |k| {
            try testing.expect(!b.keystroke(K.with(k, m)));
            try testing.expectEqual(@as(usize, 2), d.body.scroll);
        }
    }
}

test "an 80x24 terminal shows the table and the detail together" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    const dump = try render(d, 80, 24);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Tags")); // the table header
    try testing.expect(has(dump, "Second task")); // another row
    try testing.expect(has(dump, "01AAAAAAC  Second task")); // the detail
    try testing.expect(has(dump, "needed by  01AAAAAAB"));
}

test "the list/detail and body/edges splits resolve to their floors and follow a nudge" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    {
        const dump = try render(d, 80, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "needed by  01AAAAAAB")); // edges still readable at the default ratio
    }
    const list_h = d.outer.first.rect.h;
    const detail_h = d.outer.second.rect.h;
    try testing.expect(list_h >= Detail.outer_min_rows and detail_h >= Detail.outer_min_rows);
    try testing.expect(d.body_split.first.rect.h >= Detail.body_min_rows);
    try testing.expect(d.body_split.second.rect.h >= Detail.body_min_rows);
    try testing.expect(d.body_split.first.rect.h > d.body_split.second.rect.h); // body gets the larger share

    // The divider's keys move the list/detail boundary; the floor holds at the extremes.
    for (0..40) |_| _ = d.outer.control.keystroke(KS.up);
    {
        const dump = try render(d, 80, 30);
        defer testing.allocator.free(dump);
    }
    try testing.expect(d.outer.first.rect.h >= Detail.outer_min_rows);
    try testing.expect(d.outer.first.rect.h < list_h);
    for (0..80) |_| _ = d.outer.control.keystroke(KS.down);
    {
        const dump = try render(d, 80, 30);
        defer testing.allocator.free(dump);
    }
    try testing.expect(d.outer.second.rect.h >= Detail.outer_min_rows);
    try testing.expect(d.outer.first.rect.h > list_h);
}

test "the pane survives several refreshes: no stale pointer into a recycled arena" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    tabTo(d, &v.table.control);
    press(d, KS.down); // B: has a body, edges and nav ids
    try v.refresh();
    press(d, KS.down); // the decision: its content recycles the arena B's strings lived in
    try v.refresh();
    press(d, KS.up);
    try v.refresh();
    try testing.expectEqualStrings(data.fx.b, d.shown_id.?);
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "body of A"));
    try testing.expect(has(dump, "needs      01AAAAAAC [open] Second task"));
    tabTo(d, &d.edges.control);
    press(d, KS.enter); // the nav id was copied out of the recycled arena
    try testing.expectEqualStrings(data.fx.c, d.shown_id.?);
}

test "a failed re-show of the same task keeps its content and says why" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    // Pretend the pane is showing an id the store no longer resolves.
    const old = d.shown_id.?;
    d.shown_id = try testing.allocator.dupe(u8, "01ZZZZ");
    testing.allocator.free(old);
    try d.show("01ZZZZ");
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "could not refresh"));
    try testing.expect(!has(dump, "could not show this task"));
    try testing.expect(has(dump, "needed by  01AAAAAAB")); // the old content stayed
}

test "Up on the first edge and Down on the last decline, so arrows can leave the list" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    tabTo(d, &d.edges.control);
    try testing.expect(!d.edges.control.keystroke(KS.up));
    try testing.expect(d.edges.control.keystroke(KS.down)); // C: needed by B, then the arc
    try testing.expect(!d.edges.control.keystroke(KS.down));
}

test "a blocked decision is neither ruled nor awaiting: it says neither" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    try writeVerbs(&tmp, &.{&.{ "state", "01AAAAAAD", "blocked" }});
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    try d.show(data.fx.dec);
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "blocked  decision"));
    try testing.expect(!has(dump, "ruled by"));
    try testing.expect(!has(dump, "awaiting a ruling"));
}

test "a failed startup show frees everything create allocated and unhooks the list" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    Detail.test_create_fail_show = error.IoFailed;
    defer Detail.test_create_fail_show = null;
    try testing.expectError(error.IoFailed, Detail.create(testing.allocator, &store, v)); // the testing allocator checks the leaks
    try testing.expect(v.hooks.after_refresh == null);
}

test "a hard show error is not retried every tick" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    const v = try list_view.View.create(testing.allocator, &store);
    defer v.destroy();
    const d = try Detail.create(testing.allocator, &store, v);
    defer d.destroy();
    d.fail_show = error.OutOfMemory;
    d.list.table.setRowCursor(.at(1)); // the selection moves; showing it fails
    try testing.expectError(error.OutOfMemory, d.sync());
    const dump = try render(d, 100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "OutOfMemory"));
    // Further ticks see the selection already recorded: no new show attempt, no error.
    d.fail_show = error.IoFailed; // would surface if sync retried
    try d.sync();
    try d.sync();
}
