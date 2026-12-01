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

pub const Tab = enum(u1) { tasks, arcs };

pub const Screen = struct {
    gpa: Allocator,
    list: *list_view.View,
    detail: *detail_view.Detail,
    arcs: *arc_view.ArcView,

    tabs: prism.TabControl,
    pages: [2]prism.TabPage,
    active: Tab = .tasks,

    /// The terminal ring per tab (index 0 is always the tab strip), and every control in tab order
    /// for a native host, which installs its ring once and lets Windows skip hidden pages.
    tasks_ring: [11]*prism.Control,
    arcs_ring: [4]*prism.Control,
    all_ring: [12]*prism.Control,

    /// What `list.hooks.after_refresh` held before the screen took it (the pane's).
    chain_fn: ?*const fn (ctx: ?*anyopaque, store_changed: bool) void,
    chain_ctx: ?*anyopaque,
    tabs_key: *const fn (*prism.Control, u21) bool,

    pub fn create(gpa: Allocator, store: *const data.Data, list: *list_view.View, detail: *detail_view.Detail) !*Screen {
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
            .all_ring = undefined,
            .chain_fn = list.hooks.after_refresh,
            .chain_ctx = list.hooks.after_ctx,
            .tabs_key = undefined,
        };
        s.tabs = prism.TabControl.init(&s.pages);
        s.tabs_key = s.tabs.control.on_key.?;
        s.tabs.control.on_key = tabsKey;
        s.tabs.control.ctx = s;

        const own = detail.focus_all; // the list's 8, the body, the edges
        s.tasks_ring[0] = &s.tabs.control;
        @memcpy(s.tasks_ring[1..], &own);
        s.arcs_ring = .{ &s.tabs.control, &arcs.tree.control, own[8], own[9] };
        s.all_ring[0] = &s.tabs.control;
        @memcpy(s.all_ring[1..9], own[0..8]);
        s.all_ring[9] = &arcs.tree.control;
        s.all_ring[10] = own[8];
        s.all_ring[11] = own[9];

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
        self.list.hooks.after_refresh = self.chain_fn;
        self.list.hooks.after_ctx = self.chain_ctx;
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

    /// Every control in tab order, for a native host's one-time ring.
    pub fn focusOrder(self: *Screen) []const *prism.Control {
        return &self.all_ring;
    }

    fn tabsKey(c: *prism.Control, key: u21) bool {
        const s: *Screen = @ptrCast(@alignCast(c.ctx.?));
        const handled = s.tabs_key(c, key);
        s.sync() catch {};
        return handled;
    }

    fn refreshed(ctx: ?*anyopaque, store_changed: bool) void {
        const s: *Screen = @ptrCast(@alignCast(ctx.?));
        if (s.chain_fn) |f| f(s.chain_ctx, store_changed);
        if (store_changed) s.arcs.onStoreChanged();
    }

    /// The tab the TabControl shows (a click natively sets `selected` with no key).
    fn wanted(self: *const Screen) Tab {
        return if (self.tabs.selected == 1) .arcs else .tasks;
    }

    /// Follow the tab, the tree's lazy loads and selection, and the list's selection. Safe to call
    /// every tick: each part is an id compare when nothing moved.
    pub fn sync(self: *Screen) !void {
        const want = self.wanted();
        if (want != self.active) try self.switchTo(want);
        if (self.active == .arcs) try self.arcs.sync();
        try self.detail.sync();
    }

    fn switchTo(self: *Screen, want: Tab) !void {
        self.list.ring.unlight();
        self.active = want;
        self.list.ring.items = if (want == .arcs) &self.arcs_ring else &self.tasks_ring;
        self.list.ring.idx = 0; // the tab strip: the user is there
        self.list.ring.relight();
        self.arcs.active = want == .arcs;
        if (want == .arcs) return self.arcs.activate();
        // Back on the list: the pane shows the list's selection again.
        if (self.list.selectedId()) |id| try self.detail.navigate(id);
    }
};
