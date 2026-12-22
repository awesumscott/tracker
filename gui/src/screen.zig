// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The whole window: a `TabControl` ("Tasks" | "Arcs") over the detail pane. The Tasks page is the
//! list view, the Arcs page the arc tree; both drive the one pane below.
//!
//! Why a tab and not a side pane: the list is already 80 columns wide by design (its columns fill
//! an 80x24 terminal exactly), so a side pane would not fit there and would squeeze the list below
//! it everywhere; the tab costs one row and gives each view the full width. A tab is also native
//! (SysTabControl32), and the same tree serves both modes.
//!
//! The Screen owns three things the views cannot: the focus ring's contents (the hidden page's
//! controls are not offered to Tab), the one `after_refresh` chain (the pane's hook first, then the
//! tree's re-query when the store changed), and the per-tick `sync` that follows the tab, loads
//! arcs the user expanded and lets the pane follow whichever view was last driven.

const std = @import("std");
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const data = @import("data.zig");
const list_view = @import("list_view.zig");
const detail_view = @import("detail_view.zig");
const arc_view = @import("arc_view.zig");
const copy = @import("copy.zig");

pub const Tab = enum(u1) { tasks, arcs };

pub const Screen = struct {
    gpa: Allocator,
    list: *list_view.View,
    detail: *detail_view.Detail,
    arcs: *arc_view.ArcView,

    tabs: prism.TabControl,
    pages: [2]prism.TabPage,
    active: Tab = .tasks,
    /// The shared "Copy ID" menu (`setMenu`); null until the host wires one.
    copy_menu: ?*copy.Menu = null,

    /// The ring per tab (index 0 is always the tab strip). `list.ring` (what both hosts are given as
    /// `Options.ring`) is pointed at one of them by `switchTo`.
    tasks_ring: [1 + detail_view.Detail.focus_len]*prism.Control,
    arcs_ring: [5]*prism.Control,

    /// The hook the screen's `after_refresh` runs first and hands back on `destroy` (the pane's).
    chain: list_view.AfterRefresh,
    tabs_key: *const fn (*prism.Control, prism.Keystroke) bool,

    /// Hash of the selected id (active view) as of the last `sync`/refresh/tab switch; null = none yet
    /// or nothing selected. A different one at the next `sync` means the user moved the selection.
    observed: ?u64 = null,
    observed_init: bool = false,

    pub fn create(gpa: Allocator, store: *const data.Data, list: *list_view.View, detail: *detail_view.Detail, chain: list_view.AfterRefresh) !*Screen {
        const s = try gpa.create(Screen);
        errdefer gpa.destroy(s);
        const arcs = try arc_view.ArcView.create(gpa, store, detail);
        errdefer arcs.destroy();
        s.* = .{
            .gpa = gpa,
            .list = list,
            .detail = detail,
            .arcs = arcs,
            .tabs = undefined,
            .pages = .{
                .{ .title = "Tasks", .content = list.root() },
                .{ .title = "Arcs", .content = arcs.root() },
            },
            .tasks_ring = undefined,
            .arcs_ring = undefined,
            .chain = chain,
            .tabs_key = undefined,
        };
        s.tabs = prism.TabControl.init(&s.pages);
        s.tabs_key = s.tabs.control.on_keystroke.?;
        s.tabs.control.on_keystroke = tabsKey;
        s.tabs.control.ctx = s;

        const own = detail.focus_all; // the list's, the body, the edges
        s.tasks_ring[0] = &s.tabs.control;
        s.tasks_ring[1..].* = own;
        s.arcs_ring = .{ &s.tabs.control, &arcs.done_cb.control, &arcs.tree.control, own[detail_view.Detail.body_idx], own[detail_view.Detail.edges_idx] };

        detail.setTop(&s.tabs.control);
        list.hooks.after_refresh = refreshed;
        list.hooks.after_ctx = s;
        // The initial focus stays on the first filter, as before the tab strip existed.
        list.ring.unlight();
        list.ring = prism.FocusRing.init(&s.tasks_ring);
        list.ring.unlight();
        list.ring.idx = 1;
        list.ring.relight();
        return s;
    }

    /// Give the list back what `create` took over (the pane's hook and a ring over the pane's order).
    pub fn destroy(self: *Screen) void {
        self.list.hooks.after_refresh = self.chain.f;
        self.list.hooks.after_ctx = self.chain.ctx;
        self.list.ring.unlight();
        // Put the list back under the pane's grid, as before the tabs: an `invalidate` on a list control (the
        // pane's own teardown does one) walks `parent` up the spine, and it still names our freed TabControl.
        self.detail.setTop(self.list.root());
        self.list.root().parent = &self.detail.outer.control;
        self.list.ring = prism.FocusRing.init(&self.detail.focus_all);
        self.arcs.destroy();
        self.gpa.destroy(self);
    }

    pub fn root(self: *Screen) *prism.Control {
        return self.detail.root();
    }

    /// For `Options.focus_items`, which only gates whether a native host installs `Options.ring`
    /// (`list.ring`, swapped per tab by `switchTo`); the contents are not read.
    pub fn focusOrder(self: *Screen) *const [1 + detail_view.Detail.focus_len]*prism.Control {
        return &self.tasks_ring;
    }

    fn tabsKey(c: *prism.Control, ks: prism.Keystroke) bool {
        const s: *Screen = @ptrCast(@alignCast(c.ctx.?));
        const handled = s.tabs_key(c, ks);
        s.sync() catch {};
        return handled;
    }

    fn refreshed(ctx: ?*anyopaque, store_changed: bool) void {
        const s: *Screen = @ptrCast(@alignCast(ctx.?));
        if (s.chain.f) |f| f(s.chain.ctx, store_changed);
        if (store_changed) s.arcs.onStoreChanged();
        // A refresh keeps or loses the row on its own: whatever it left selected is the new baseline,
        // so `sync` does not read that move as the user's.
        s.observe();
    }

    fn selectionKey(self: *const Screen) ?u64 {
        const id = self.copyTarget() orelse return null;
        return std.hash.Wyhash.hash(0, &id);
    }

    fn observe(self: *Screen) void {
        self.observed = self.selectionKey();
        self.observed_init = true;
    }

    /// A watcher note, on the status line of the tab the user is looking at.
    pub fn setNote(self: *Screen, msg: []const u8) void {
        if (self.active == .arcs) self.arcs.setStatus(msg) else self.list.setNote(msg);
    }

    /// The host's input hook (`list.hooks.input`, the watcher's `onInput`): stamp a keypress.
    fn stampInput(self: *Screen) void {
        if (self.list.hooks.input) |f| f(self.list.hooks.ctx);
    }

    /// The tab the TabControl shows (a click natively sets `selected` with no key).
    fn wanted(self: *const Screen) Tab {
        return if (self.tabs.selected.get(null) == 1) .arcs else .tasks;
    }

    /// Compare-and-stamp the selection: a move since the last look is the user's. The tick runs this BEFORE
    /// the store poll, because a live refresh re-baselines the selection (`refreshed`) and would hide the move.
    pub fn noteMoves(self: *Screen) void {
        const key = self.selectionKey();
        if (self.observed_init and key != self.observed) self.stampInput();
        self.observed = key;
        self.observed_init = true;
    }

    /// Follow the tab, the tree's lazy loads and selection, and the list's selection. Safe to call
    /// every tick: each part is an id compare when nothing moved.
    pub fn sync(self: *Screen) !void {
        // The "Copy ID" menu belongs to the row it was opened for: close it once that row is not the
        // selected one (a live refresh dropped or moved it, a click or key went elsewhere). Deferred so a failing step below cannot skip it; it reads the state as the failure left it.
        defer if (self.copy_menu) |m| {
            const target = self.copyTarget();
            m.guard(data.idSlice(&target));
        };
        const want = self.wanted();
        if (want != self.active) try self.switchTo(want);
        // A selection that moved since the last look with no refresh in between was the user's (a native
        // click or arrow reaches the table/tree, not `on_keystroke`): count it as input so a live refresh defers.
        // Stamping twice with a terminal key is harmless (`noteInput` just sets last_input = now).
        self.noteMoves();
        if (self.active == .arcs) try self.arcs.sync();
        try self.detail.sync();
    }

    /// The id the active view would copy now, or null when it has nothing selected.
    fn copyTarget(self: *const Screen) ?data.Id {
        if (self.active == .arcs) return self.arcs.selectedCopyId();
        return self.list.selectedId();
    }

    /// Wire the one "Copy ID" menu into both views and the per-tick guard.
    pub fn setMenu(self: *Screen, menu: ?*copy.Menu) void {
        self.copy_menu = menu;
        self.list.copy_menu = menu;
        self.arcs.copy_menu = menu;
    }

    /// Every terminal key, ahead of the focused control (`Options.on_keystroke`): the list's input stamp.
    pub fn hostKey(ctx: ?*anyopaque, ks: prism.Keystroke) bool {
        const s: *Screen = @ptrCast(@alignCast(ctx.?));
        return list_view.View.hostKey(s.list, ks);
    }

    /// Modified keys the window owns, ahead of the focused control (`Options.on_key_edge`, terminal only):
    /// the split nudges (`Detail.splitEdge`).
    pub fn hostEdge(ctx: ?*anyopaque, edge: prism.KeyEdge) bool {
        const s: *Screen = @ptrCast(@alignCast(ctx.?));
        if (!s.detail.splitEdge(edge)) return false;
        if (edge.action == .down) s.stampInput(); // a keypress, as `View.hostKey` stamps one
        return true;
    }

    fn switchTo(self: *Screen, want: Tab) !void {
        if (self.copy_menu) |m| m.close();
        // A tab switch is the user's (no refresh switches tabs): it counts as input, and the new view's
        // selection becomes the baseline so it is not stamped a second time as a "move".
        self.stampInput();
        self.list.ring.unlight();
        self.active = want;
        self.list.ring.items = if (want == .arcs) &self.arcs_ring else &self.tasks_ring;
        self.list.ring.idx = 0; // the tab strip: the user is there
        self.list.ring.relight();
        self.arcs.active = want == .arcs;
        self.detail.follow_list = want == .tasks; // the tree drives the pane while it is shown
        if (want == .arcs) {
            defer self.observe();
            return self.arcs.activate();
        }
        self.observe();
        // Back on the list: the pane shows the list's selection again.
        // Always follow, even an empty selection: a node the tree navigated to must not outlive the switch.
        const cur = self.list.selectedId();
        try self.detail.follow(data.idSlice(&cur));
    }
};
