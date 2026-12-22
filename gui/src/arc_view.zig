// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The arc tree: the whole arc forest as a prism `TreeView` (a SysTreeView32 natively): roots, their
//! direct members and own prereqs, nested arcs as subtrees.
//!
//! Data: ONE `trk tree --json` (no id) per refresh. It is the store's own answer, so nothing is
//! derived here: roots (arcs no other arc holds by a direct `in`), nesting, and each arc's
//! `standing`, `drained`, `progress{done,total}` and `compacted_count`. A node is either expanded
//! (`children`) or `seen` (expanded elsewhere in the reply, which may come LATER); a seen node
//! shows its arc facts from the expanded twin, found by id across the whole forest.
//!
//! Labels: `[ ]` open `[x]` done `[~]` blocked `[-]` dropped `[a]` archived `[c]` claimed `[s]`
//! submitted, as `trk tree` prints them (an open declared decision reads `[?]` once the reply carries `decision`). An arc
//! reads `[ ] short (tail) title`, the tail first so a long title cannot push it off an 80 column
//! screen: `(done/total)`, `(drained)` (nothing non-parked left: ready for its close-out), `(standing)`
//! (a perpetual category: never drained-to-close), `(complete)` (its own state is done), each followed
//! by ` +Ngc` when N members were graduated by `compact`. The graduated MEMBERS are not listed:
//! the forest carries only their count, and fetching them would be one `tree <arc>` per arc.
//! A child reached `via:"needs"` under an ARC is that arc's own prereq, not a member, and does not
//! count in its progress: it is prefixed `needs ` so it is never read as membership. Below a task
//! every child is a prereq, so nothing is marked there.
//!
//! "show done" (a checkbox over the tree, unticked by default) unticked leaves out nodes in a completed state
//! (done, dropped, archived) unless remaining work sits below them, so a closed arc with open members stays.
//! It filters the reply already held; it never re-queries, and an expanded node it hides is expanded on return.
//!
//! The tree follows the store, not the list filters: `onStoreChanged` re-queries (the list view's
//! `after_refresh` reports `store_changed`), keeping expansion and selection by PATH of ids (a task
//! reached under two arcs is two nodes). A hidden tree only marks itself stale.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const data = @import("data.zig");
const detail_view = @import("detail_view.zig");
const list_view = @import("list_view.zig");
const copy = @import("copy.zig");
const State = @import("tracker").model.State;
const trk_cli = @import("trk_cli");
const DoubleArena = @import("double_arena.zig").DoubleArena;

/// Open this many root arcs on the first build; more than that start collapsed.
pub const auto_open = 2;

pub const Kind = enum {
    arc,
    task,
    /// A row that is text only (the undecodable count).
    note,
};

/// What a node stands for. Strings live in the generation arena with the nodes.
pub const Meta = struct {
    id: []const u8,
    /// Ids from the root down, `/`-joined: the node's identity across rebuilds.
    key: []const u8,
    kind: Kind,
};

/// What a state this build does not know (a newer trk's reply) shows: distinct from `[?]`, which is
/// an open decision.
pub const unknown_mark = "[!]";

/// The state mark `trk tree` prints. `state` is the CLI/JSON spelling, mapped through
/// `State.fromString` and then the CLI's own `stateMarker`, so the two cannot drift.
pub fn mark(state: []const u8, decision: bool) []const u8 {
    const st = State.fromString(state) orelse return unknown_mark;
    if (decision and st == .open) return "[?]";
    return trk_cli.stateMarker(st);
}

/// A completed state (done, dropped, archived): what "show done" hides. A state this build does not know is kept.
fn completed(state: []const u8) bool {
    const st = State.fromString(state) orelse return false;
    return st.satisfiesPrereq();
}

fn satisfied(state: []const u8) bool {
    return std.mem.eql(u8, state, "done") or std.mem.eql(u8, state, "archived");
}

pub const ArcView = struct {
    gpa: Allocator,
    store: *const data.Data,
    detail: *detail_view.Detail,

    /// "show done": unticked, nodes in a completed state (done, dropped, archived: what trk's "remaining"
    /// excludes) are left out of the tree unless remaining work sits below them. A view filter only:
    /// toggling it rebuilds from the last reply without re-querying.
    done_cb: prism.Checkbox,
    tree: prism.TreeView,
    status: prism.TextBlock,
    page_kids: [3]*prism.Control,
    page: prism.Grid,

    /// The nodes and what they stand for; double-buffered like the list's rows. The TreeView holds
    /// `roots` (in the front arena) and its own flattened rows, which point into those nodes.
    gen: DoubleArena,
    metas: std.AutoHashMapUnmanaged(*const prism.TreeNode, Meta) = .empty,

    /// The last `tree --json` reply, and the expanded node of every id in it (a `seen` node's facts).
    forest: ?data.Reply(data.Forest) = null,
    byid: std.StringHashMapUnmanaged(*const data.TreeNode) = .empty,
    /// Path keys of the expanded nodes (gpa-owned), carried across rebuilds.
    expanded: std.StringHashMapUnmanaged(void) = .empty,

    /// The id last shown in the detail pane from this tree.
    shown: ?[]u8 = null,
    built: bool = false,
    /// True while the Arcs tab is the visible one; a store change while hidden only sets `stale`.
    active: bool = false,
    stale: bool = true,
    /// Nodes of the last reply that did not decode (schema drift).
    undecodable: usize = 0,
    status_buf: [160]u8 = undefined,
    /// How many forest queries ran (tests watch that filter edits and ticks do not re-query).
    queries: usize = 0,
    /// Test hook: fail the next query with this.
    fail_load: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {},

    tree_key: *const fn (*prism.Control, prism.Keystroke) bool,
    /// The "Copy ID" row menu, shared with the list (`main` sets it; null: Ctrl+C still copies, no menu).
    copy_menu: ?*copy.Menu = null,

    const page_cols = [_]prism.Track{.{ .star = 1 }};
    const page_rows = [_]prism.Track{ .auto, .{ .star = 1 }, .auto };
    const page_place = [_]prism.GridPos{ .{ .row = 0 }, .{ .row = 1 }, .{ .row = 2 } };

    pub fn create(gpa: Allocator, store: *const data.Data, detail: *detail_view.Detail) !*ArcView {
        const v = try gpa.create(ArcView);
        errdefer gpa.destroy(v);
        v.* = .{
            .gpa = gpa,
            .store = store,
            .detail = detail,
            .done_cb = prism.Checkbox.init("show done", false),
            .tree = undefined,
            .status = prism.TextBlock.init(""),
            .page_kids = undefined,
            .page = undefined,
            .gen = DoubleArena.init(gpa),
            .tree_key = undefined,
        };
        errdefer v.gen.deinit();
        v.tree = try prism.TreeView.init(gpa, &.{}); // not a generation arena: those are reset under the control
        errdefer v.tree.deinit();
        v.tree_key = v.tree.control.on_keystroke.?;
        v.tree.control.on_keystroke = treeKey;
        v.tree.control.ctx = v;
        v.tree.on_context = onContext; // prism's typed hook: right-click, Menu key, Shift+F10, native and terminal
        v.done_cb.on_change = onShowDone;
        v.done_cb.control.ctx = v;
        v.page_kids = .{ &v.done_cb.control, &v.tree.control, &v.status.control };
        v.page = try prism.Grid.init(&page_cols, &page_rows, &v.page_kids, &page_place);
        return v;
    }

    pub fn destroy(self: *ArcView) void {
        self.freeExpanded();
        self.expanded.deinit(self.gpa);
        self.byid.deinit(self.gpa);
        if (self.forest) |*f| f.deinit();
        self.tree.deinit();
        self.gen.deinit();
        if (self.shown) |s| self.gpa.free(s);
        self.gpa.destroy(self);
    }

    pub fn root(self: *ArcView) *prism.Control {
        return &self.page.control;
    }

    pub fn showDone(self: *const ArcView) bool {
        return self.done_cb.isChecked();
    }

    /// The "show done" toggle flipped: rebuild from the reply already held (expansion and selection kept).
    fn onShowDone(c: *prism.Control, _: bool, ctx: ?*anyopaque) void {
        _ = c;
        const self: *ArcView = @ptrCast(@alignCast(ctx.?));
        if (self.detail.list.hooks.input) |f| f(self.detail.list.hooks.ctx);
        if (!self.built or self.forest == null) return;
        self.rebuild() catch |e| return self.noteFailure(e);
        self.sync() catch {};
    }

    fn freeExpanded(self: *ArcView) void {
        var it = self.expanded.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.expanded.clearRetainingCapacity();
    }

    /// The node under the tree cursor, or null on an empty tree.
    pub fn selected(self: *const ArcView) ?*const Meta {
        if (self.tree.rows.len == 0) return null;
        const node = self.tree.rows[@min(self.tree.cursor, self.tree.rows.len - 1)].node;
        return self.metas.getPtr(node);
    }

    pub fn rowCount(self: *const ArcView) usize {
        return self.tree.rows.len;
    }

    // ------------------------------------------------------------ query

    /// Re-query the forest and rebuild the nodes (expansion and the selection kept by path). A refused
    /// reply keeps the old tree and says why in the status line; a hard error is returned.
    pub fn refresh(self: *ArcView) !void {
        self.queries += 1;
        if (builtin.is_test) if (self.fail_load) |e| return e;
        var reply = try self.store.forest();
        if (reply.refusal()) |r| {
            self.setStatus(list_view.firstLine(r));
            reply.deinit();
            return;
        }
        try self.install(reply);
    }

    /// Take ownership of `reply` (freed on failure) as the current forest and rebuild.
    pub fn install(self: *ArcView, reply: data.Reply(data.Forest)) !void {
        const gpa = self.gpa;
        var r = reply;
        var owned = false;
        errdefer if (!owned) r.deinit();
        var byid: std.StringHashMapUnmanaged(*const data.TreeNode) = .empty;
        errdefer if (!owned) byid.deinit(gpa);
        for (r.value().?.roots) |*n| try index(gpa, &byid, n);

        if (self.forest) |*f| f.deinit();
        self.byid.deinit(gpa);
        self.forest = r;
        self.byid = byid;
        owned = true; // from here the reply belongs to `self`
        if (!self.built and r.value().?.roots.len <= auto_open) {
            for (r.value().?.roots) |n| try self.expandKey(n.id);
        }
        self.stale = false;
        try self.rebuild();
        self.built = true;
    }

    /// The expanded occurrence of every id; a `seen` node is a reference to it.
    fn index(gpa: Allocator, map: *std.StringHashMapUnmanaged(*const data.TreeNode), n: *const data.TreeNode) !void {
        if (!n.seen) {
            const gop = try map.getOrPut(gpa, n.id);
            if (!gop.found_existing) gop.value_ptr.* = n;
        }
        for (n.children) |*c| try index(gpa, map, c);
    }

    fn expandKey(self: *ArcView, key: []const u8) !void {
        if (self.expanded.contains(key)) return;
        const k = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(k);
        try self.expanded.put(self.gpa, k, {});
    }

    // ------------------------------------------------------------ building

    const Builder = struct {
        v: *ArcView,
        a: Allocator,
        metas: *std.AutoHashMapUnmanaged(*const prism.TreeNode, Meta),

        /// Whether `n` is in the tree: always with "show done"; else when it is not completed or remaining
        /// work sits below it (a seen node's children are its twin's, shown there, so only its own state counts).
        fn visible(b: *const Builder, n: *const data.TreeNode) bool {
            if (b.v.showDone() or !completed(n.state)) return true;
            if (n.seen) return false;
            for (n.children) |*c| if (b.visible(c)) return true;
            return false;
        }

        fn tail(b: *Builder, f: *const data.TreeNode) ![]const u8 {
            const word: []const u8 = if (satisfied(f.state))
                "complete"
            else if (f.standing)
                "standing"
            else if (f.drained)
                "drained"
            else
                try b.a.print("{d}/{d}", .{ f.done, f.total });
            if (f.compacted_count == 0) return b.a.print("({s})", .{word});
            return b.a.print("({s} +{d}gc)", .{ word, f.compacted_count });
        }

        /// `n` (a node of the reply) into `dst`, whose address is final: label, meta, then its children.
        fn node(b: *Builder, dst: *prism.TreeNode, n: *const data.TreeNode, parent_key: ?[]const u8, parent_arc: bool) anyerror!void {
            const key = if (parent_key) |p| try b.a.print("{s}/{s}", .{ p, n.id }) else try b.a.dupe(u8, n.id);
            // A seen node is a reference: its arc facts are the expanded twin's.
            const f: *const data.TreeNode = if (n.seen) (b.v.byid.get(n.id) orelse n) else n;
            const prefix: []const u8 = if (parent_arc and n.via != null and std.mem.eql(u8, n.via.?, "needs")) "needs " else "";
            const suffix: []const u8 = if (n.seen) "  (seen)" else "";
            const label = if (f.arc)
                try b.a.print("{s}{s} {s} {s} {s}{s}", .{ prefix, mark(n.state, f.decision or n.decision), n.short, try b.tail(f), n.title, suffix })
            else
                try b.a.print("{s}{s} {s} {s}{s}", .{ prefix, mark(n.state, f.decision or n.decision), n.short, n.title, suffix });
            dst.* = .{ .label = label, .expanded = b.v.expanded.contains(key) };
            try b.metas.put(b.a, dst, .{ .id = try b.a.dupe(u8, n.id), .key = key, .kind = if (f.arc) .arc else .task });
            if (n.seen or n.children.len == 0) return;
            var count: usize = 0;
            for (n.children) |*c| count += @intFromBool(b.visible(c));
            if (count == 0) return;
            const kids = try b.a.alloc(prism.TreeNode, count);
            dst.children = kids;
            var i: usize = 0;
            for (n.children) |*c| if (b.visible(c)) {
                try b.node(&kids[i], c, key, f.arc);
                i += 1;
            };
        }
    };

    /// Build the nodes for the current forest into the spare arena and swap them in. Expansion is read
    /// back from the nodes being replaced (the control toggles it in place); the cursor goes back to the
    /// node with the same path, else the same id, else stays clamped.
    pub fn rebuild(self: *ArcView) !void {
        const gpa = self.gpa;
        if (self.built) {
            var fresh: std.StringHashMapUnmanaged(void) = .empty;
            errdefer {
                var k = fresh.keyIterator();
                while (k.next()) |x| gpa.free(x.*);
                fresh.deinit(gpa);
            }
            var it = self.metas.iterator();
            while (it.next()) |e| {
                if (!e.key_ptr.*.expanded) continue;
                const k = try gpa.dupe(u8, e.value_ptr.key);
                errdefer gpa.free(k);
                const gop = try fresh.getOrPut(gpa, k);
                if (gop.found_existing) gpa.free(k);
            }
            // A remembered path with no node now (hidden by "show done", or gone from the store) keeps its
            // expansion for when it is back; one that has a node took the node's own state above.
            var old = self.expanded.keyIterator();
            while (old.next()) |ok| {
                if (fresh.contains(ok.*) or self.hasKey(ok.*)) continue;
                const k = try gpa.dupe(u8, ok.*);
                errdefer gpa.free(k);
                try fresh.put(gpa, k, {});
            }
            self.freeExpanded();
            self.expanded.deinit(gpa);
            self.expanded = fresh;
        }
        // The cursor's identity, copied out before the old arena goes.
        var want_key: ?[]u8 = null;
        var want_id: ?[]u8 = null;
        defer {
            if (want_key) |k| gpa.free(k);
            if (want_id) |k| gpa.free(k);
        }
        if (self.selected()) |m| {
            want_key = try gpa.dupe(u8, m.key);
            want_id = try gpa.dupe(u8, m.id);
        }

        const fv = self.forest.?.value().?;
        const bad = fv.skippedTotal();
        self.undecodable = bad;
        const a = self.gen.begin(null);
        errdefer self.gen.abort(); // building failed: the tree still points at the front
        var metas: std.AutoHashMapUnmanaged(*const prism.TreeNode, Meta) = .empty; // arena-backed: never freed on its own
        const roots = blk: {
            var b: Builder = .{ .v = self, .a = a, .metas = &metas };
            var shown: usize = 0;
            for (fv.roots) |*r| shown += @intFromBool(b.visible(r));
            const rs = try a.alloc(prism.TreeNode, shown + @intFromBool(bad != 0));
            var i: usize = 0;
            for (fv.roots) |*r| if (b.visible(r)) {
                try b.node(&rs[i], r, null, false);
                i += 1;
            };
            if (bad != 0) {
                const last = &rs[shown];
                last.* = .{ .label = try a.print("(+{d} undecodable)", .{bad}) };
                try metas.put(a, last, .{ .id = "", .key = "/undecodable", .kind = .note });
            }
            break :blk rs;
        };

        // Swap. From here the new nodes are the tree's; the old arena goes once the control has re-flattened.
        self.tree.roots = roots;
        self.metas = metas;
        defer self.gen.commit();
        try self.tree.rebuild();

        if (want_key) |k| {
            var by_id: ?usize = null;
            var by_key: ?usize = null;
            for (self.tree.rows, 0..) |row, i| {
                const m = self.metas.getPtr(row.node) orelse continue;
                if (by_key == null and std.mem.eql(u8, m.key, k)) by_key = i;
                if (by_id == null and want_id != null and m.kind != .note and std.mem.eql(u8, m.id, want_id.?)) by_id = i;
            }
            if (by_key orelse by_id) |i| self.tree.setCursor(i);
        }
        self.updateStatus();
    }

    /// Whether a node of the current tree has this path key.
    fn hasKey(self: *const ArcView, key: []const u8) bool {
        var it = self.metas.valueIterator();
        while (it.next()) |m| if (std.mem.eql(u8, m.key, key)) return true;
        return false;
    }

    fn updateStatus(self: *ArcView) void {
        var arcs: usize = 0;
        var it = self.byid.valueIterator();
        while (it.next()) |n| if (n.*.arc) {
            arcs += 1;
        };
        const roots = self.forest.?.value().?.roots.len;
        const hidden: []const u8 = if (self.showDone()) "" else ", done hidden";
        const m = if (self.undecodable != 0)
            std.mem.print(&self.status_buf, "{d} arcs, {d} roots{s}  (+{d} undecodable)", .{ arcs, roots, hidden, self.undecodable })
        else
            std.mem.print(&self.status_buf, "{d} arcs, {d} roots{s}", .{ arcs, roots, hidden });
        self.setStatus(m catch "");
    }

    pub fn setStatus(self: *ArcView, msg: []const u8) void {
        const m = msg[0..@min(msg.len, self.status_buf.len)];
        if (@intFromPtr(m.ptr) != @intFromPtr(&self.status_buf)) @memcpy(self.status_buf[0..m.len], m);
        self.status.text.set(self.status_buf[0..m.len]);
        self.status.control.invalidate(.measure);
    }

    // ------------------------------------------------------------ following

    /// Show the selected node in the detail pane when it is a different one from the last shown.
    pub fn sync(self: *ArcView) !void {
        if (!self.built) return;
        const m = self.selected() orelse return;
        if (m.kind == .note) return;
        if (self.shown) |s| if (std.mem.eql(u8, s, m.id)) return;
        const keep = try self.gpa.dupe(u8, m.id);
        if (self.shown) |s| self.gpa.free(s);
        self.shown = keep; // recorded before showing: a failing show is not retried every tick
        try self.detail.navigate(keep);
    }

    /// The Arcs tab became visible: build (or re-query a stale tree) and show its selection.
    pub fn activate(self: *ArcView) !void {
        self.active = true;
        if (!self.built or self.stale) self.refresh() catch |e| self.noteFailure(e);
        if (self.shown) |s| self.gpa.free(s);
        self.shown = null; // the pane may be showing a list selection meanwhile
        try self.sync();
    }

    /// The store changed (the list view's `after_refresh` with `store_changed`): re-query when the
    /// tree is on screen, else remember to on the next activation. Never fails: a problem lands in
    /// the status line and the tree keeps its last good content. Not retried until the next change.
    pub fn onStoreChanged(self: *ArcView) void {
        self.stale = true;
        if (!self.active) return;
        self.refresh() catch |e| self.noteFailure(e);
        self.sync() catch {};
    }

    fn noteFailure(self: *ArcView, e: anyerror) void {
        var buf: [96]u8 = undefined;
        self.setStatus(data.fmtError(&buf, "arc refresh failed", e));
    }

    fn notifier(self: *ArcView) copy.Notify {
        return .{ .ctx = self, .f = noteCtx };
    }

    fn noteCtx(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *ArcView = @ptrCast(@alignCast(ctx.?));
        self.setStatus(msg);
    }

    /// The id the selected row stands for, or null on an empty tree or the undecodable-count note.
    pub fn selectedCopyId(self: *const ArcView) ?data.Id {
        const m = self.selected() orelse return null;
        return if (m.kind == .note) null else data.idFrom(m.id);
    }

    /// Copy the selected node's full id to the clipboard (Ctrl+C, or the row menu's "Copy ID"); the status
    /// line says what happened.
    pub fn copySelectedId(self: *ArcView) void {
        const id = self.selectedCopyId();
        copy.copyId(data.idSlice(&id) orelse "", self.notifier());
    }

    /// A right-click, the Menu key or Shift+F10 on the tree (prism's `TreeView.on_context`, in every projection):
    /// the row asked about is already the cursor (the keyboard asks about the cursor row), so open "Copy ID" for
    /// it. Nothing opens on the blank area or when there is nothing to copy.
    fn onContext(c: *prism.Control, node: ?*prism.TreeNode, x: u16, y: u16, ctx: ?*anyopaque) void {
        _ = ctx;
        const n = node orelse return;
        const self: *ArcView = @ptrCast(@alignCast(c.ctx.?));
        const menu = self.copy_menu orelse return;
        self.sync() catch {}; // the pane follows the row the request just selected
        const m = self.metas.getPtr(n) orelse return;
        if (m.kind == .note) return;
        const id = m.id;
        _ = menu.openFor(c, x, y, id, self.notifier());
    }

    /// The tree's keys: arrows leave it at its ends (Up on the first row, Down on the last decline,
    /// so the host moves focus), and any key re-syncs the detail pane.
    fn treeKey(c: *prism.Control, ks: prism.Keystroke) bool {
        const self: *ArcView = @ptrCast(@alignCast(c.ctx.?));
        const tv = &self.tree;
        if (copy.isCopyChord(ks)) { // Ctrl+C: copy the selected id
            // Input like any key (list_view's `tableKey` does the same), so a live refresh defers.
            if (self.detail.list.hooks.input) |f| f(self.detail.list.hooks.ctx);
            self.copySelectedId();
            return true;
        }
        if (tv.rows.len != 0) {
            if (detail_view.isStep(ks, .arrow_up) and tv.cursor == 0) return false;
            if (detail_view.isStep(ks, .arrow_down) and tv.cursor + 1 >= tv.rows.len) return false;
        }
        const handled = self.tree_key(c, ks);
        self.sync() catch {};
        return handled;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const screen_mod = @import("screen.zig");
const watch = @import("watch.zig");
const KS = data.keys;

/// The whole window over a fixture store (the list, the pane, the tabs and the tree).
const Rig = struct {
    v: *list_view.View,
    d: *detail_view.Detail,
    s: *screen_mod.Screen,

    fn init(store: *const data.Data) !Rig {
        const v = try list_view.View.create(testing.allocator, store);
        errdefer v.destroy();
        const d = try detail_view.Detail.create(testing.allocator, store, v);
        errdefer d.destroy();
        const s = try screen_mod.Screen.create(testing.allocator, store, v, d, d.refreshChain());
        return .{ .v = v, .d = d, .s = s };
    }

    fn deinit(self: *Rig) void {
        self.s.destroy();
        self.d.destroy();
        self.v.destroy();
    }

    /// One key as the terminal loop routes it (`enix_term.routeKey`): a chord with a modifier is offered as a key
    /// edge first (the screen's `hostEdge`, then the focused control), then every key goes through
    /// `prism.routeLoopKey` with the screen's key hook and the ring, `raw_arrows = false`.
    fn press(self: *Rig, ks: prism.Keystroke) void {
        if (ks == .chord and !ks.chord.mods.isNone()) {
            var edges = prism.KeyEdges{};
            if (edges.tap(null, .{ .f = screen_mod.Screen.hostEdge, .ctx = self.s }, &self.v.ring, ks.chord.key, ks.chord.mods)) return;
        }
        _ = prism.routeLoopKey(null, .{ .f = screen_mod.Screen.hostKey, .ctx = self.s }, &self.v.ring, ks, false);
    }

    fn tabTo(self: *Rig, c: *prism.Control) void {
        var guard: usize = 0;
        while (self.v.ring.focused().? != c and guard < 20) : (guard += 1) self.press(KS.tab);
        std.debug.assert(self.v.ring.focused().? == c);
    }

    /// Focus the tab strip and move to the Arcs tab.
    fn goArcs(self: *Rig) void {
        self.tabTo(&self.s.tabs.control);
        self.press(KS.right);
        std.debug.assert(self.s.active == .arcs);
    }

    fn render(self: *Rig, w: u16, h: u16) ![]u8 {
        return data.renderRoot(self.s.root(), w, h, true);
    }

    /// The label of the tree row under the cursor.
    fn cursorLabel(self: *Rig) []const u8 {
        const tv = &self.s.arcs.tree;
        return tv.rows[tv.cursor].node.label;
    }

    /// Move the tree cursor down until its label starts with `prefix`.
    fn downTo(self: *Rig, prefix: []const u8) void {
        var guard: usize = 0;
        while (!std.mem.startsWith(u8, self.cursorLabel(), prefix) and guard < 40) : (guard += 1) self.press(KS.down);
        std.debug.assert(std.mem.startsWith(u8, self.cursorLabel(), prefix));
    }
};

const has = data.has;
const writeVerbs = data.writeVerbs;

fn arcFixture(tmp: *testing.TmpDir) !data.Data {
    const d = try data.fixtureStoreExtra(tmp, data.fx_arcs.log);
    try writeVerbs(tmp, &.{&.{"compact"}}); // graduates the dropped member of the drained arc
    return d;
}

/// More arcs for the parity test: a needs-only arc S (A needs it; nothing holds it by `in`), a standing
/// arc T, a parked member P of the drained arc, and a member G of the nested arc with an outside prereq X.
const more_log =
    \\{"op":"add","id":"01AAAAAAP0000000000000000P","title":"Needs-only arc","short":"01AAAAAAP","ts":1040}
    \\{"op":"arcDeclare","id":"01AAAAAAP0000000000000000P","declared":true,"ts":1041}
    \\{"op":"dep","from":"01AAAAAAA0000000000000000A","to":"01AAAAAAP0000000000000000P","ts":1042}
    \\{"op":"add","id":"01AAAAAAM0000000000000000M","title":"Standing arc","short":"01AAAAAAM","ts":1043}
    \\{"op":"arcDeclare","id":"01AAAAAAM0000000000000000M","declared":true,"ts":1044}
    \\{"op":"arcStanding","id":"01AAAAAAM0000000000000000M","standing":true,"ts":1045}
    \\{"op":"add","id":"01AAAAAAN0000000000000000N","title":"Parked stub","short":"01AAAAAAN","tags":["parked"],"ts":1046}
    \\{"op":"in","task":"01AAAAAAN0000000000000000N","arc":"01AAAAAAH0000000000000000H","seq":3,"ts":1047}
    \\{"op":"add","id":"01AAAAAAQ0000000000000000Q","title":"Outside prereq","short":"01AAAAAAQ","ts":1048}
    \\{"op":"dep","from":"01AAAAAAG0000000000000000G","to":"01AAAAAAQ0000000000000000Q","ts":1049}
    \\
;

fn moreFixture(tmp: *testing.TmpDir) !data.Data {
    const d = try data.fixtureStoreExtra(tmp, data.fx_arcs.log ++ more_log);
    try writeVerbs(tmp, &.{&.{"compact"}});
    return d;
}

fn findNode(nodes: []const data.TreeNode, id: []const u8) ?*const data.TreeNode {
    for (nodes) |*n| {
        if (!n.seen and std.mem.eql(u8, n.id, id)) return n;
        if (findNode(n.children, id)) |f| return f;
    }
    return null;
}

test "a state this build does not know shows a mark distinct from an open decision" {
    try testing.expectEqualStrings("[ ]", mark("open", false));
    try testing.expectEqualStrings("[?]", mark("open", true));
    try testing.expectEqualStrings("[c]", mark("claimed", false));
    try testing.expectEqualStrings("[s]", mark("submitted", false));
    try testing.expectEqualStrings(unknown_mark, mark("frobnicated", false));
    try testing.expect(!std.mem.eql(u8, unknown_mark, mark("open", true)));
}

test "the forest facts the view shows are the store's: roots, progress, standing, parked, graduated, needs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try moreFixture(&tmp);
    var f = try store.forest();
    defer f.deinit();
    const roots = f.value().?.roots;
    // A needs S, but a needs edge never nests: S, T, H and A are all roots.
    try testing.expectEqual(@as(usize, 4), roots.len);
    for (roots) |r| try testing.expect(r.arc);
    const a = findNode(roots, data.fx.arc).?;
    try testing.expectEqual(@as(usize, 3), a.total); // B, C and the nested arc; the needs-edge to S is no member
    const nested = findNode(roots, data.fx_arcs.nested).?;
    try testing.expectEqual(@as(usize, 1), nested.total); // G's outside prereq does not change it
    try testing.expectEqualStrings(data.fx.arc, nested.parents[0]);
    const h = findNode(roots, data.fx_arcs.drained).?;
    try testing.expect(h.drained);
    try testing.expectEqual(@as(usize, 1), h.total); // the parked stub is not counted
    try testing.expectEqual(@as(usize, 1), h.compacted_count);
    try testing.expect(findNode(roots, "01AAAAAAM0000000000000000M").?.standing);

    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    // Four roots: nothing opened. Open A and look at it.
    try testing.expectEqual(@as(usize, 4), rig.s.arcs.rowCount());
    rig.press(KS.right);
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "[ ] 01AAAAAAA (0/3) Arc root"));
        try testing.expect(has(dump, "[ ] 01AAAAAAH (drained +1gc) Drained arc"));
        try testing.expect(has(dump, "[ ] 01AAAAAAM (standing) Standing arc"));
        try testing.expect(has(dump, "[ ] 01AAAAAAP (drained) Needs-only arc")); // a root, whatever the order
        // Under A: its needs edge to the arc is a distinct, seen reference, not a member.
        try testing.expect(has(dump, "needs [ ] 01AAAAAAP (drained) Needs-only arc  (seen)"));
        try testing.expect(has(dump, "[ ] 01AAAAAAF (0/1) Nested arc"));
    }
    // The nested arc's member shows its own prereq below it, unmarked (a prereq of a task).
    rig.downTo("[ ] 01AAAAAAF");
    rig.press(KS.right);
    rig.press(KS.right);
    rig.press(KS.right);
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "[ ] 01AAAAAAG Nested member"));
    try testing.expect(has(dump, "[ ] 01AAAAAAQ Outside prereq"));
    try testing.expectEqual(@as(usize, 1), rig.s.arcs.queries); // one forest load for all of it
}

test "the tree shows arcs with member progress, drained, nested arcs and graduated counts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.s.arcs.done_cb.set(true); // the whole forest, completed nodes included

    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Tasks"));
    try testing.expect(has(dump, "Arcs"));
    // Two roots, both opened (<= auto_open). A has B, C and the nested arc: 0 of 3 satisfied.
    try testing.expect(has(dump, "[ ] 01AAAAAAA (0/3) Arc root"));
    try testing.expect(has(dump, "[ ] 01AAAAAAB First task"));
    try testing.expect(has(dump, "[ ] 01AAAAAAC Second task"));
    try testing.expect(has(dump, "(seen)")); // C is B's prereq and A's member
    try testing.expect(has(dump, "01AAAAAAF (0/1) Nested arc"));
    try testing.expect(!has(dump, "Nested member")); // collapsed
    // The standalone arc: its done member satisfies it (drained), one member was graduated.
    try testing.expect(has(dump, "[ ] 01AAAAAAH (drained +1gc) Drained arc"));
    try testing.expect(has(dump, "[x] 01AAAAAAI Finished member"));
    try testing.expect(has(dump, "3 arcs, 2 roots"));
    try testing.expect(!has(dump, "Tags")); // the Tasks page is not on screen
}

test "a closed arc reads complete; more than two roots are not opened for you" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const third =
        \\{"op":"add","id":"01AAAAAAK0000000000000000K","title":"Third arc","short":"01AAAAAAK","ts":1040}
        \\{"op":"arcDeclare","id":"01AAAAAAK0000000000000000K","declared":true,"ts":1041}
        \\
    ;
    const store = try data.fixtureStoreExtra(&tmp, data.fx_arcs.log ++ third);
    try writeVerbs(&tmp, &.{&.{ "state", "01AAAAAAH", "done" }});
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.s.arcs.done_cb.set(true); // the closed arc is completed with nothing below it: shown only with done
    try testing.expectEqual(@as(usize, 3), rig.s.arcs.rowCount());
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(!has(dump, "First task"));
    try testing.expect(has(dump, "[x] 01AAAAAAH (complete) Drained arc"));
    try testing.expect(has(dump, "[ ] 01AAAAAAK (drained) Third arc"));
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.press(KS.right); // opening is local: no further query
    try testing.expectEqual(@as(usize, 1), rig.s.arcs.queries);
    try testing.expect(rig.s.arcs.rowCount() > 3);
}

test "selecting a node shows it in the pane and moves the list cursor when it is listed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    try testing.expectEqualStrings(data.fx.arc, rig.d.shown_id.?);
    rig.press(KS.down); // B
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
    try testing.expectEqualStrings(data.fx.b, &rig.v.selectedId().?);
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "01AAAAAAB  First task"));
        try testing.expect(has(dump, "body of A"));
    }
    // The nested arc is not in the list: the pane shows it, the list cursor stays on the last listed node passed (C).
    rig.downTo("[ ] 01AAAAAAF");
    try testing.expectEqualStrings(data.fx_arcs.nested, rig.d.shown_id.?);
    try testing.expectEqualStrings(data.fx.c, &rig.v.selectedId().?);
    // Back on Tasks the pane follows the list selection again.
    rig.tabTo(&rig.s.tabs.control);
    rig.press(KS.left);
    try testing.expect(rig.s.active == .tasks);
    try testing.expectEqualStrings(data.fx.c, rig.d.shown_id.?);
}

test "a live refresh keeps expansion and selection by path and shows what changed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;

    rig.downTo("[ ] 01AAAAAAF");
    rig.press(KS.right); // expand the nested arc
    rig.press(KS.right); // step into its first child
    try testing.expect(std.mem.startsWith(u8, rig.cursorLabel(), "[ ] 01AAAAAAG Nested member"));
    try testing.expectEqualStrings(data.fx_arcs.nested_member, rig.d.shown_id.?);

    try writeVerbs(&tmp, &.{
        &.{ "add", "Late member", "--in", "01AAAAAAF" },
        &.{ "state", "01AAAAAAB", "done" },
    });
    const q = av.queries;
    try rig.v.refresh(); // a filter edit's refresh is not a store change
    try testing.expectEqual(q, av.queries);
    try rig.v.refreshLive();
    try testing.expectEqual(q + 1, av.queries);

    try testing.expect(std.mem.startsWith(u8, rig.cursorLabel(), "[ ] 01AAAAAAG Nested member"));
    try testing.expectEqualStrings(data.fx_arcs.nested_member, av.selected().?.id);
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Late member"));
    try testing.expect(has(dump, "[x] 01AAAAAAB First task"));
    try testing.expect(has(dump, "01AAAAAAA (1/3) Arc root"));
    try testing.expect(has(dump, "01AAAAAAF (0/2) Nested arc"));
}

test "a store change while the tree is hidden re-queries once it is shown" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const av = rig.s.arcs;
    try testing.expectEqual(@as(usize, 0), av.queries);
    try writeVerbs(&tmp, &.{&.{ "add", "Early member", "--in", "01AAAAAAA" }});
    try rig.v.refreshLive();
    try testing.expectEqual(@as(usize, 0), av.queries); // hidden: only marked stale
    rig.goArcs();
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Early member"));
}

test "undecodable nodes are skipped and counted, not a blank tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;
    const json =
        \\{"roots":[{"id":"01AAAAAAA0000000000000000A","short":"01AAAAAAA","title":"Arc root","state":"open","arc":true,
        \\ "progress":{"done":0,"total":1},"children":[
        \\ {"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"First task","state":"open","via":"in","seq":1,"children":[]},
        \\ {"id":42},"junk"]}, 7]}
    ;
    const parsed = try std.json.parseFromSlice(data.Forest, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try av.install(.{ .gpa = testing.allocator, .result = .{ .ok = parsed }, .warnings = try testing.allocator.dupe(u8, "") });
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "[ ] 01AAAAAAB First task"));
        try testing.expect(has(dump, "(+3 undecodable)")); // two bad children and one bad root
        try testing.expect(!has(dump, "Second task"));
        try testing.expect(has(dump, "undecodable)")); // also in the status line
    }
    try testing.expectEqual(@as(usize, 3), av.undecodable);
    // The note is text only: selecting it shows nothing new in the pane.
    rig.downTo("(+3");
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
    // And it offers nothing to copy: the context request on the note row opens no menu.
    const menu = try copy.Menu.create(testing.allocator);
    defer menu.destroy(testing.allocator);
    menu.layer.bounds = .{ .w = 100, .h = 30 }; // as the terminal projection publishes before any key or click
    av.copy_menu = menu;
    defer av.copy_menu = null;
    try testing.expect(av.tree.requestContext(av.tree.cursor, 4, 5));
    try testing.expect(!menu.isOpen());
}

test "an open decision reads [?] when the reply says decision" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    const json =
        \\{"roots":[{"id":"01AAAAAAA0000000000000000A","short":"01AAAAAAA","title":"Arc root","state":"open","arc":true,
        \\ "progress":{"done":0,"total":1},"children":[
        \\ {"id":"01AAAAAAD0000000000000000D","short":"01AAAAAAD","title":"A decision","state":"open","via":"in","seq":1,"decision":true,"children":[]},
        \\ {"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"Plain","state":"open","via":"in","seq":2,"children":[]}]}]}
    ;
    const parsed = try std.json.parseFromSlice(data.Forest, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try rig.s.arcs.install(.{ .gpa = testing.allocator, .result = .{ .ok = parsed }, .warnings = try testing.allocator.dupe(u8, "") });
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "[?] 01AAAAAAD A decision"));
    try testing.expect(has(dump, "[ ] 01AAAAAAB Plain"));
}

test "a hard error while the tab is first shown says so instead of a blank tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.s.arcs.fail_load = error.AccessDenied;
    rig.goArcs();
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "arc refresh failed: AccessDenied"));
}

test "a failed refresh keeps the tree, says why, and is not retried every tick" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;
    const rows = av.rowCount();
    av.fail_load = error.AccessDenied;
    try rig.v.refreshLive();
    const q = av.queries;
    try rig.s.sync();
    try rig.s.sync();
    try rig.s.sync();
    try testing.expectEqual(q, av.queries);
    try testing.expectEqual(rows, av.rowCount());
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "arc refresh failed: AccessDenied"));
    try testing.expect(has(dump, "(0/3) Arc root"));
}

test "while Arcs is shown the pane keeps the tree's selection through a live refresh" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.press(KS.down); // B
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
    try writeVerbs(&tmp, &.{&.{ "state", "01AAAAAAB", "done" }}); // B leaves the open list
    try rig.v.refreshLive();
    try rig.s.sync();
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
    try testing.expectEqualStrings(data.fx.b, rig.s.arcs.selected().?.id);
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "01AAAAAAB  First task"));
    rig.tabTo(&rig.s.tabs.control);
    rig.press(KS.left);
    try testing.expect(rig.d.shown_id != null and !std.mem.eql(u8, rig.d.shown_id.?, data.fx.b));
}

test "the views survive refreshes with a different selection between them (no stale arena)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    try rig.v.refreshLive();
    rig.press(KS.down);
    rig.press(KS.down);
    try rig.v.refreshLive(); // the labels the control drew from live in the arena this recycles
    rig.press(KS.up);
    rig.press(KS.right);
    try rig.v.refreshLive();
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Arc root"));
    try testing.expect(has(dump, "Drained arc"));
    try testing.expectEqual(@as(usize, 26), rig.s.arcs.selected().?.id.len);
    rig.press(KS.down); // keys still work on the rebuilt nodes
    try testing.expectEqual(@as(usize, 26), rig.s.arcs.selected().?.id.len);
}

test "80x24: the tab strip, the tree and the pane fit together" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    {
        const dump = try rig.render(80, 24);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "Tasks"));
        try testing.expect(has(dump, "Tags")); // the list page is the default
    }
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.press(KS.down);
    const dump = try rig.render(80, 24);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "01AAAAAAA (0/3) Arc root"));
    try testing.expect(has(dump, "01AAAAAAB  First task")); // the pane
    try testing.expect(has(dump, "arcs, 2 roots"));
}

test "a long title does not push the arc's progress off an 80 column screen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    try writeVerbs(&tmp, &.{&.{ "add", "An arc whose title runs on and on and on and on and on and on and on and on and on and on and on", "--arc" }});
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    const dump = try rig.render(80, 24);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "(drained) An arc whose title"));
    try testing.expect(has(dump, "(0/3) Arc root"));
}

test "Tab skips the hidden page's controls; Up at the first row leaves the tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.press(KS.tab); // tab strip -> the "show done" toggle
    try testing.expect(rig.v.ring.focused().? == &rig.s.arcs.done_cb.control);
    rig.press(KS.tab); // -> tree
    try testing.expect(rig.v.ring.focused().? == &rig.s.arcs.tree.control);
    rig.press(KS.tab); // -> the pane's body, never a filter on the hidden Tasks page
    try testing.expect(rig.v.ring.focused().? == &rig.d.body.control);
    rig.press(KS.tab);
    rig.press(KS.tab); // -> the tab strip again
    try testing.expect(rig.v.ring.focused().? == &rig.s.tabs.control);
    rig.press(KS.tab);
    rig.press(KS.tab);
    try testing.expectEqual(@as(usize, 0), rig.s.arcs.tree.cursor);
    rig.press(KS.up); // declined at the first row: the host moves focus back to the toggle above it
    try testing.expect(rig.v.ring.focused().? == &rig.s.arcs.done_cb.control);
}

test "show done: off by default, completed nodes are left out unless remaining work is below them; ticked, they return" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    const queries = rig.s.arcs.queries;
    const hidden = struct {
        fn check(r: *Rig) !void {
            try testing.expect(!r.s.arcs.showDone());
            const dump = try r.render(100, 30);
            defer testing.allocator.free(dump);
            try testing.expect(has(dump, "☐ show done"));
            try testing.expect(!has(dump, "Finished member"));
            try testing.expect(has(dump, "(drained +1gc) Drained arc")); // open itself: kept, though nothing below it is
            try testing.expect(has(dump, "01AAAAAAC Second task"));
            try testing.expect(has(dump, "3 arcs, 2 roots, done hidden"));
        }
    };
    try hidden.check(&rig);
    rig.tabTo(&rig.s.arcs.done_cb.control);
    rig.press(KS.space);
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "☑ show done"));
        try testing.expect(has(dump, "[x] 01AAAAAAI Finished member")); // its arc already expanded
        try testing.expect(has(dump, "3 arcs, 2 roots"));
        try testing.expect(!has(dump, "done hidden"));
    }
    rig.press(KS.space);
    try hidden.check(&rig);
    try testing.expectEqual(queries, rig.s.arcs.queries); // a view filter: no re-query
}

test "show done: a completed node holding remaining work stays; a completed one with none below goes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    try writeVerbs(&tmp, &.{
        &.{ "state", "01AAAAAAA", "done" }, // the root closes over its still-open members
        &.{ "state", "01AAAAAAG", "done" }, // the nested arc's only member: that arc has nothing left
        &.{ "state", "01AAAAAAF", "done" },
    });
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.s.arcs.done_cb.set(true);
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.downTo("[x] 01AAAAAAF");
    rig.press(KS.right); // open the nested arc before it is hidden
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "Nested member"));
    }
    rig.s.arcs.done_cb.set(false);
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "01AAAAAAA (complete) Arc root"));
        try testing.expect(has(dump, "01AAAAAAC Second task"));
        try testing.expect(!has(dump, "Nested arc"));
    }
    rig.s.arcs.done_cb.set(true);
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Nested member")); // its expansion outlived being hidden
}

test "real trk output: an open decision member reads [?]" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    try writeVerbs(&tmp, &.{&.{ "decision", "Which carrier?", "--in", "01AAAAAAA" }});
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "[?] "));
    try testing.expect(has(dump, "Which carrier?"));
}

test "back on Tasks with an empty list, the pane shows nothing, not the node the tree left it on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.v.search_in.setText("no such title anywhere");
    try rig.v.refresh();
    try testing.expectEqual(@as(usize, 0), rig.v.rowCount());
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.press(KS.down);
    try testing.expect(rig.d.shown_id != null); // the tree drives the pane
    rig.tabTo(&rig.s.tabs.control);
    rig.press(KS.left);
    try testing.expect(rig.s.active == .tasks);
    try testing.expect(rig.d.shown_id == null);
}

test "a watcher note reaches the status line of the active tab" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.s.setNote("live refresh failed: X");
    try testing.expect(has(rig.v.panes[2], "live refresh failed: X"));
    rig.goArcs();
    rig.s.setNote("live refresh failed: Y");
    try testing.expectEqualStrings("live refresh failed: Y", rig.s.arcs.status.text.get(null));
}

test "Ctrl+C on the tree counts as input" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    var clip = copy.FakeClip{};
    clip.install();
    defer clip.uninstall();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.v.hooks.input = countInput;
    stamps = 0;
    _ = rig.s.arcs.tree.control.keystroke(KS.ctrl_c);
    try testing.expect(stamps >= 1);
}

test "Ctrl+C copies the selected node's full id and the status line says so" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try moreFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    var clip = copy.FakeClip{};
    clip.install();
    defer clip.uninstall();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);

    rig.downTo("[ ] 01AAAAAAH"); // the drained arc, by its short label
    const want = rig.s.arcs.selected().?.id;
    try testing.expectEqual(@as(usize, 26), want.len); // the FULL id, not the short
    rig.press(KS.ctrl_c);
    try testing.expectEqualStrings(want, clip.got());
    var msg: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&msg, "copied {s}", .{want}), rig.s.arcs.status.text.get(null));
}

test "the tree's typed on_context opens Copy ID on the row asked about; the blank area opens nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try moreFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    var clip = copy.FakeClip{};
    clip.install();
    defer clip.uninstall();
    const menu = try copy.Menu.create(testing.allocator);
    defer menu.destroy(testing.allocator);
    menu.layer.bounds = .{ .w = 100, .h = 30 }; // as the terminal projection publishes before any key or click
    rig.s.arcs.copy_menu = menu;
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const tv = &rig.s.arcs.tree;
    try testing.expect(tv.on_context != null);
    try testing.expect(tv.control.on_context_request != null); // prism's own cell-face routing to it

    // A row (as the keyboard's cursor row or a click resolves it): selected, and its id is the one offered.
    try testing.expect(tv.requestContext(3, 4, 5));
    try testing.expectEqual(@as(usize, 3), tv.cursor);
    try testing.expect(menu.isOpen());
    try testing.expectEqualStrings(rig.s.arcs.selected().?.id, menu.current());

    // The menu row copies it.
    try testing.expect(menu.menu.control.keystroke(KS.enter));
    try testing.expectEqualStrings(rig.s.arcs.selected().?.id, clip.got());
    try testing.expect(std.mem.startsWith(u8, rig.s.arcs.status.text.get(null), "copied "));

    // The blank area (no node) offers nothing: reopen on a row first (the fired row above closed the menu),
    // then a null-node request must leave that menu exactly as it was, not open another or close it.
    try testing.expect(tv.requestContext(3, 4, 5));
    try testing.expect(menu.isOpen());
    const before = menu.current();
    try testing.expect(tv.requestContext(null, 1, 2));
    try testing.expect(menu.isOpen());
    try testing.expectEqualStrings(before, menu.current());
    menu.close();

    // A tree with no menu wired offers nothing either.
    rig.s.arcs.copy_menu = null;
    try testing.expect(tv.requestContext(2, 4, 5));
    try testing.expect(!menu.isOpen());
}

test "the Menu key and Shift+F10 open Copy ID on the table and the tree through the terminal routing; other F10 chords do not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try moreFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const menu = try copy.Menu.create(testing.allocator);
    defer menu.destroy(testing.allocator);
    menu.layer.bounds = .{ .w = 100, .h = 30 };
    rig.s.setMenu(menu);
    defer rig.s.setMenu(null);
    const K = prism.Keystroke;
    const requests = [_]K{ K.key(.context_menu), K.with(.f10, .{ .shift = true }) };
    const not_requests = [_]K{ K.key(.f10), K.with(.f10, .{ .shift = true, .ctrl = true }), K.with(.f10, .{ .shift = true, .alt = true }) };

    // The task table (laid out, so the keyboard request has a shown rect to anchor at).
    testing.allocator.free(try rig.render(100, 30));
    rig.tabTo(&rig.v.table.control);
    for (requests) |ks| {
        rig.press(ks);
        try testing.expect(menu.isOpen());
        try testing.expectEqualStrings(&rig.v.selectedId().?, menu.current());
        menu.close();
    }
    for (not_requests) |ks| {
        rig.press(ks);
        try testing.expect(!menu.isOpen());
    }

    // The arc tree, on a task row.
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.downTo("[ ] 01AAAAAAH");
    testing.allocator.free(try rig.render(100, 30));
    for (requests) |ks| {
        rig.press(ks);
        try testing.expect(menu.isOpen());
        try testing.expectEqualStrings(rig.s.arcs.selected().?.id, menu.current());
        menu.close();
    }
    for (not_requests) |ks| {
        rig.press(ks);
        try testing.expect(!menu.isOpen());
    }
}

test "a right-click on a tree row, through the router, selects it and opens Copy ID" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try moreFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const menu = try copy.Menu.create(testing.allocator);
    defer menu.destroy(testing.allocator);
    menu.layer.bounds = .{ .w = 100, .h = 30 }; // as the terminal projection publishes before any key or click
    rig.s.arcs.copy_menu = menu;
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const tv = &rig.s.arcs.tree;
    testing.allocator.free(try rig.render(100, 30)); // lays the tree out so rows are hit-testable
    const root = rig.s.root();
    const r = tv.item(2).control.rect;
    var router = prism.PointerRouter{ .buttonless_motion = false };
    const scene = prism.PointerScene{ .root = root, .overlay = &menu.layer };
    _ = router.input(scene, .{ .down = .{ .x = r.x + 1, .y = r.y, .button = .secondary } });
    _ = router.input(scene, .{ .up = .{ .x = r.x + 1, .y = r.y, .button = .secondary } }); // the request is made on release
    try testing.expectEqual(@as(usize, 2), tv.cursor);
    try testing.expect(menu.isOpen());
    try testing.expectEqualStrings(rig.s.arcs.selected().?.id, menu.current());
    // The press-release must not have been closed by the tree's own sync guard: a sync keeps it open.
    rig.s.setMenu(menu);
    try rig.s.sync();
    try testing.expect(menu.isOpen());
}

test "the Copy ID menu closes when its row is no longer the selected one, the tab changes or the row vanishes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const menu = try copy.Menu.create(testing.allocator);
    defer menu.destroy(testing.allocator);
    menu.layer.bounds = .{ .w = 100, .h = 30 }; // as the terminal projection publishes before any key or click
    rig.s.setMenu(menu);
    const v = rig.v;

    // Selection moved: the menu was for the first row.
    try testing.expect(v.table.requestContext(.at(0), 2, 3));
    try testing.expect(menu.isOpen());
    try rig.s.sync();
    try testing.expect(menu.isOpen()); // still the selected row: stays
    v.table.setRowCursor(.at(1));
    try rig.s.sync();
    try testing.expect(!menu.isOpen());

    // The row vanished from the view (a filter excluded it, as a live refresh would).
    const target = try testing.allocator.dupe(u8, &v.selectedId().?);
    defer testing.allocator.free(target);
    try testing.expect(v.table.requestContext(.at(1), 2, 3));
    try testing.expectEqualStrings(target, menu.current());
    v.search_in.setText("zzz-no-such-task");
    try v.refresh();
    try testing.expect(v.selectedId() == null);
    try rig.s.sync();
    try testing.expect(!menu.isOpen());
    v.search_in.setText("");
    try v.refresh();

    // A tab change closes it even when the same id is selected on both sides.
    try testing.expect(v.table.requestContext(.at(0), 2, 3));
    rig.goArcs();
    try testing.expect(!menu.isOpen());
    try testing.expectEqual(@as(usize, 0), menu.layer.count);
}

var stamps: usize = 0;
fn countInput(_: ?*anyopaque) void {
    stamps += 1;
}

test "a selection change between ticks (no key) counts as input; a refresh alone, or one that drops the row, does not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const v = rig.v;
    v.hooks.input = countInput;
    stamps = 0;

    try rig.s.sync(); // first look: baseline, not a move
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 0), stamps);

    v.table.setRowCursor(.at(1)); // a native click/arrow: no on_keystroke
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 1), stamps);
    try rig.s.sync(); // same selection next tick: nothing more
    try testing.expectEqual(@as(usize, 1), stamps);

    // A refresh that keeps the selected id is not input.
    try v.refresh();
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 1), stamps);

    // A refresh that loses the row moves the selection without the user.
    v.search_in.setText("zzz-no-such-task");
    try v.refresh();
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 1), stamps);
    v.search_in.setText("");
    try v.refresh();
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 1), stamps);
}

fn watchRefresh(ctx: ?*anyopaque, live: bool) anyerror!void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    return if (live) v.refreshLive() else v.refresh();
}

var watch_now: u64 = 0;
fn watchClock(_: *const watch.Watcher) prism.Instant {
    return prism.Instant.fromMicros(watch_now);
}

test "a native move followed by a live refresh in the same tick is stamped first, so the refresh defers" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    var w = watch.Watcher.init(&store, .{ .ctx = rig.v, .refresh = watchRefresh });
    w.clock = watchClock;
    rig.v.hooks.ctx = &w;
    rig.v.hooks.input = watch.Watcher.onInput;
    watch_now = 1_000_000;
    try rig.s.sync(); // baseline

    const grown = try std.mem.concat(testing.allocator, u8, &.{ data.fixture_log, "{\"op\":\"add\",\"id\":\"01AAAAAAF0000000000000000F\",\"title\":\"Late\",\"short\":\"01AAAAAAF\",\"ts\":2000}\n" });
    defer testing.allocator.free(grown);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".tracker/log.jsonl", .data = grown });

    rig.v.table.setRowCursor(.at(1)); // a native click: no key
    // main.onTick: stamp moves, then poll.
    rig.s.noteMoves();
    try testing.expect(!w.poll(prism.Instant.fromMicros(1_200_000)));
    try testing.expectEqual(@as(usize, 0), w.refreshes); // deferred: the user is active
    try testing.expect(w.last_input != null);
}

test "a live refresh that the list filter refuses still reaches the arc tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const q = rig.s.arcs.queries;
    rig.v.priority_in.setText("bogus"); // the list refuses this filter
    try rig.v.refreshLive();
    try testing.expect(rig.s.arcs.queries > q);
}

test "a tab switch counts as input once, and the new view's selection is the baseline" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.v.hooks.input = countInput;
    try rig.s.sync();
    stamps = 0;

    rig.s.tabs.selected.set(1); // a native click on the tab: no key
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 1), stamps);
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 1), stamps); // not stamped again as a "selection move"

    rig.s.tabs.selected.set(0);
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 2), stamps);
    try rig.s.sync();
    try testing.expectEqual(@as(usize, 2), stamps);
}

test "the split nudge keys resize both dividers through the host hook, floors held, on either tab" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const D = detail_view.Detail;
    const hook = prism.HostEdgeHook{ .f = screen_mod.Screen.hostEdge, .ctx = rig.s };
    const send = struct {
        /// One keystroke as a terminal delivers it: a `down` and a synthetic `up`, host hook first (`KeyEdges.tap`).
        fn f(r: *Rig, h: prism.HostEdgeHook, n: D.Nudge) void {
            const up = switch (n) {
                .outer_up, .body_up => true,
                else => false,
            };
            const mods: prism.Mods = switch (n) {
                .outer_up, .outer_down => .{ .ctrl = true },
                else => .{ .ctrl = true, .alt = true },
            };
            var edges = prism.KeyEdges{};
            const took = edges.tap(null, h, &r.v.ring, if (up) .arrow_up else .arrow_down, mods);
            std.debug.assert(took);
        }
    }.f;
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    const top = rig.d.outer.first.rect.h;
    const body = rig.d.body_split.first.rect.h;

    for (0..3) |_| send(&rig, hook, D.Nudge.outer_down);
    for (0..2) |_| send(&rig, hook, D.Nudge.body_up);
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    try testing.expect(rig.d.outer.first.rect.h > top);
    try testing.expect(rig.d.body_split.first.rect.h < body);

    // Past the ends the floors hold (and the keys stay consumed).
    for (0..60) |_| send(&rig, hook, D.Nudge.outer_up);
    for (0..60) |_| send(&rig, hook, D.Nudge.body_down);
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    try testing.expect(rig.d.outer.first.rect.h >= D.outer_min_rows);
    try testing.expect(rig.d.body_split.second.rect.h >= D.body_min_rows);
    try testing.expect(rig.d.body_split.first.rect.h >= D.body_min_rows);
    for (0..60) |_| send(&rig, hook, D.Nudge.outer_down);
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    try testing.expect(rig.d.outer.second.rect.h >= D.outer_min_rows);

    // The same keys work on the Arcs tab, and focus did not move.
    rig.goArcs();
    const focused = rig.v.ring.focused().?;
    const before = rig.d.outer.first.rect.h;
    for (0..4) |_| send(&rig, hook, D.Nudge.outer_up);
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    try testing.expect(rig.d.outer.first.rect.h < before);
    try testing.expect(rig.v.ring.focused().? == focused);

    // Other keys and modifier sets are not claimed: they stay with the focused control or fall back to the plain arrow.
    const E = prism.KeyEdge;
    try testing.expect(!rig.d.splitEdge(E{ .key = .arrow_right, .action = .down, .mods = .{ .ctrl = true } }));
    try testing.expect(!rig.d.splitEdge(E{ .key = .arrow_up, .action = .down })); // plain Up
    try testing.expect(!rig.d.splitEdge(E{ .key = .arrow_up, .action = .down, .mods = .{ .alt = true } }));
    try testing.expect(!rig.d.splitEdge(E{ .key = .arrow_up, .action = .down, .mods = .{ .shift = true } }));
    try testing.expect(!rig.d.splitEdge(E{ .key = .arrow_down, .action = .down, .mods = .{ .alt = true, .shift = true } }));
    try testing.expect(!rig.d.splitEdge(E{ .key = .arrow_down, .action = .down, .mods = .{ .ctrl = true, .shift = true } }));
    try testing.expect(!rig.d.splitEdge(E{ .key = .p, .action = .down, .mods = .{ .ctrl = true } })); // the old Ctrl+P is gone
}

test "the terminal bytes for the nudge chords decode to the chords nudgeOf claims, and no other arrow chord" {
    const D = detail_view.Detail;
    const Case = struct { bytes: []const u8, want: ?D.Nudge };
    const cases = [_]Case{
        .{ .bytes = "\x1b[1;5A", .want = .outer_up }, // Ctrl+Up
        .{ .bytes = "\x1b[1;5B", .want = .outer_down },
        .{ .bytes = "\x1b[1;7A", .want = .body_up }, // Ctrl+Alt+Up
        .{ .bytes = "\x1b[1;7B", .want = .body_down },
        .{ .bytes = "\x1b[1;2A", .want = null }, // Shift
        .{ .bytes = "\x1b[1;3B", .want = null }, // Alt
        .{ .bytes = "\x1b[1;4A", .want = null }, // Alt+Shift
        .{ .bytes = "\x1b[1;6A", .want = null }, // Ctrl+Shift
        .{ .bytes = "\x1b[1;5C", .want = null }, // Ctrl+Right
    };
    for (cases) |c| {
        var dec = prism.enix_term.Decoder{};
        var got: ?D.Nudge = null;
        var seen = false;
        for (c.bytes) |b| switch (dec.feed(b)) {
            .keystroke => |ks| switch (ks) {
                .chord => |ch| {
                    seen = true;
                    got = D.nudgeOf(.{ .key = ch.key, .action = .down, .mods = ch.mods });
                },
                .text => {},
            },
            else => {},
        };
        try testing.expect(seen);
        try testing.expectEqual(c.want, got);
    }
    // The control bytes the old nudges used (Ctrl+P/N/U/D) decode to their Ctrl+letter chords, which the
    // terminal offers as edges too: none of them is a nudge.
    for ([_]u8{ 0x10, 0x0E, 0x15, 0x04 }, [_]prism.Key{ .p, .n, .u, .d }) |b, k| {
        var dec = prism.enix_term.Decoder{};
        const ch = dec.feed(b).keystroke.chord;
        try testing.expectEqual(k, ch.key);
        try testing.expect(ch.mods.eql(.{ .ctrl = true }));
        try testing.expectEqual(@as(?D.Nudge, null), D.nudgeOf(.{ .key = ch.key, .action = .down, .mods = ch.mods }));
    }
}

/// The persistent frame loop (`terminal.runOpts` keeps one `FrameGate`) next to a full relayout of the same tree.
const Frames = struct {
    rig: *Rig,
    gate: prism.FrameGate,
    back: prism.Surface,
    force: bool = true,
    const w: u16 = 100;
    const h: u16 = 30;
    const area = prism.Rect{ .x = 0, .y = 0, .w = w, .h = h };

    fn init(rig: *Rig) !Frames {
        return .{ .rig = rig, .gate = prism.FrameGate.init(rig.s.root(), null), .back = try prism.Surface.init(testing.allocator, w, h) };
    }

    fn deinit(self: *Frames) void {
        self.back.deinit(testing.allocator);
    }

    /// One persistent-gate frame, then a full relayout by a fresh Scheduler (every node measure-dirty); the two must
    /// be byte-equal. With `detail`, the detail pane must be on screen too (a blanked pane is the failure seen).
    fn check(self: *Frames, detail: bool) !void {
        if (self.gate.begin(area, self.force)) {
            @memset(self.back.cells, .{});
            self.rig.s.root().render(&self.back);
        }
        self.force = false;
        const got = try data.dumpSurface(&self.back);
        defer testing.allocator.free(got);
        if (detail) {
            try testing.expect(has(got, "|01AAAAAAC  Second task"));
            try testing.expect(has(got, "needed by  01AAAAAAB"));
        }
        var full = try prism.Surface.init(testing.allocator, w, h);
        defer full.deinit(testing.allocator);
        var sched = prism.Scheduler.init(self.rig.s.root());
        sched.invalidateAll();
        _ = sched.frame(&full, area);
        const want = try data.dumpSurface(&full);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, got);
    }
};

test "persistent scheduler (the terminal loop): every nudge steps exactly one row, never blanks the pane, and matches a full relayout (01M941TEA)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const hook = prism.HostEdgeHook{ .f = screen_mod.Screen.hostEdge, .ctx = rig.s };
    var fr = try Frames.init(&rig);
    defer fr.deinit();
    const Chord = struct { mods: prism.Mods, up: bool };
    const chords = [_]Chord{
        .{ .mods = .{ .ctrl = true }, .up = true },
        .{ .mods = .{ .ctrl = true }, .up = false },
        .{ .mods = .{ .ctrl = true, .alt = true }, .up = true },
        .{ .mods = .{ .ctrl = true, .alt = true }, .up = false },
    };
    try fr.check(true);
    var prev_list: i32 = rig.d.outer.first.rect.h;
    var prev_body: i32 = rig.d.body_split.first.rect.h;
    for (chords) |ch| {
        for (0..4) |_| {
            var edges = prism.KeyEdges{};
            try testing.expect(edges.tap(null, hook, &rig.v.ring, if (ch.up) .arrow_up else .arrow_down, ch.mods));
            try fr.check(true);
            const lh: i32 = rig.d.outer.first.rect.h;
            const bh: i32 = rig.d.body_split.first.rect.h;
            const step: i32 = if (ch.up) -1 else 1;
            // exactly the one divider moves, one row (these four presses sit far from every floor); the outer one
            // also resizes the body column under it, so only the body chord pins the body split's own height
            try testing.expectEqual(if (ch.mods.alt) prev_list else prev_list + step, lh);
            if (ch.mods.alt) try testing.expectEqual(prev_body + step, bh);
            prev_list = lh;
            prev_body = bh;
        }
    }

    // A press at the floor is a no-op: the height and the stored ratio (bit for bit) hold.
    for (0..60) |_| _ = rig.d.splitEdge(.{ .key = .arrow_up, .action = .down, .mods = .{ .ctrl = true } });
    try fr.check(true);
    const at_floor = rig.d.outer.first.rect.h;
    const ratio_bits: u32 = @bitCast(rig.d.outer.ratio);
    var edges = prism.KeyEdges{};
    try testing.expect(edges.tap(null, hook, &rig.v.ring, .arrow_up, .{ .ctrl = true }));
    try fr.check(true);
    try testing.expectEqual(at_floor, rig.d.outer.first.rect.h);
    try testing.expectEqual(ratio_bits, @as(u32, @bitCast(rig.d.outer.ratio)));

    // A drag of the divider through the real handler: the first pane tracks the pointer, and every frame
    // (the first move included) equals a full relayout.
    const sv = &rig.d.outer;
    const div: i32 = sv.first.rect.h;
    try testing.expect(sv.control.on_pointer_event.?(&sv.control, .{ .phase = .down, .x = 3, .y = div }, .{}));
    var want: i32 = div;
    for ([_]i32{ 2, 3, 5, 9 }) |dy| {
        want = div + dy;
        try testing.expect(sv.control.on_pointer_event.?(&sv.control, .{ .phase = .move, .x = 3, .y = want }, .{}));
        try fr.check(true);
        try testing.expectEqual(want, @as(i32, sv.first.rect.h));
    }
    _ = sv.control.on_pointer_event.?(&sv.control, .{ .phase = .up, .x = 3, .y = want }, .{});

    // The Arcs tab, same loop.
    rig.goArcs();
    fr.force = true;
    try fr.check(false);
    for ([_]bool{ true, true, false, false }) |up| {
        var e2 = prism.KeyEdges{};
        try testing.expect(e2.tap(null, hook, &rig.v.ring, if (up) .arrow_up else .arrow_down, .{ .ctrl = true }));
        const before: i32 = rig.d.outer.first.rect.h;
        try fr.check(false);
        try testing.expectEqual(before + if (up) @as(i32, -1) else 1, @as(i32, rig.d.outer.first.rect.h));
    }
}

test "a nudge on a split too short for its floors leaves the stored ratio alone (01M941TEA, prism 01M9452AD)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try data.fixtureStore(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    const D = detail_view.Detail;
    const ctrl: prism.Mods = .{ .ctrl = true };
    const ctrl_alt: prism.Mods = .{ .ctrl = true, .alt = true };
    // Body/edges at 30 rows with the list maxed: the body column is too short for body_min_rows on both sides.
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    for (0..60) |_| _ = rig.d.splitEdge(.{ .key = .arrow_down, .action = .down, .mods = ctrl });
    {
        const dump = try rig.render(80, 30);
        testing.allocator.free(dump);
    }
    const body_bits: u32 = @bitCast(rig.d.body_split.ratio);
    const ext: i32 = rig.d.body_split.control.rect.h;
    try testing.expect((ext - 1) < 2 * @as(i32, D.body_min_rows)); // the regime under test
    try testing.expect(rig.d.splitEdge(.{ .key = .arrow_up, .action = .down, .mods = ctrl_alt }));
    try testing.expectEqual(body_bits, @as(u32, @bitCast(rig.d.body_split.ratio)));
    // List/detail in a 12-row terminal: 11 rows of pool cannot hold two 6-row floors.
    rig.d.outer.ratio = 0.2;
    {
        const dump = try rig.render(80, 12);
        testing.allocator.free(dump);
    }
    const outer_ext: i32 = rig.d.outer.control.rect.h;
    try testing.expect((outer_ext - 1) < 2 * @as(i32, D.outer_min_rows)); // the regime under test
    const outer_bits: u32 = @bitCast(rig.d.outer.ratio);
    try testing.expect(rig.d.splitEdge(.{ .key = .arrow_down, .action = .down, .mods = ctrl }));
    try testing.expect(rig.d.splitEdge(.{ .key = .arrow_up, .action = .down, .mods = ctrl }));
    try testing.expectEqual(outer_bits, @as(u32, @bitCast(rig.d.outer.ratio)));
}
