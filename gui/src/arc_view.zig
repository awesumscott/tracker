// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The arc tree: every arc as a prism `TreeView` (a SysTreeView32 natively), its members and
//! their prereq nesting below it, nested arcs as subtrees, and the members `compact` graduated
//! listed last under each arc.
//!
//! Data. One `list --all --fields ...` per refresh names the arcs (a row with `arc`), who nests in
//! whom (`arcs` edges: an arc with none is a root) and each arc's member progress, from which
//! drained is derived exactly as `Store.arcDrained` does (every direct, non-`parked` member
//! satisfied; vacuously true with none). Each arc's own content is `tree --json <arc>`, loaded
//! LAZILY: a collapsed arc carries one placeholder child so it can expand, and the first
//! expansion loads it. A store with 145 arcs costs one list call plus one tree call per arc the
//! user opened, not 146. Roots are auto-opened only when there are `auto_open` or fewer.
//!
//! Marks: `[ ]` open `[x]` done `[~]` blocked `[-]` dropped `[a]` archived `[c]` claimed `[s]`
//! submitted `[?]` open decision, as `trk tree` prints them; `[gc]` a graduated (compacted)
//! member. An arc shows `(done/total)`, `(drained)` (open, nothing non-parked left to do:
//! ready for its close-out judgment) or `(complete)` (its own state is done: the judgment made).
//!
//! The tree follows the store, not the list filters: `onStoreChanged` re-queries (the list view's
//! `after_refresh` reports `store_changed`), keeping expansion and selection by PATH of ids (a task
//! reached under two arcs is two nodes). A hidden tree only marks itself stale.

const std = @import("std");
const Allocator = std.mem.Allocator;
const prism = @import("prism");
const data = @import("data.zig");
const detail_view = @import("detail_view.zig");

/// Open this many root arcs (and load them) on the first build; more than that start collapsed.
pub const auto_open = 2;
/// Nesting guard for arcs inside arcs (the store is acyclic; a merge-forged loop must not hang the build).
const max_depth = 24;

pub const Kind = enum {
    arc,
    task,
    compacted,
    /// A row that is text only (the "expand to load" stub, a load failure, an undecodable count).
    note,
};

/// What a node stands for. Strings live in the generation arena with the nodes.
pub const Meta = struct {
    id: []const u8,
    /// Ids from the root down, `/`-joined: the node's identity across rebuilds.
    key: []const u8,
    kind: Kind,
    /// An arc whose `tree` has not been loaded (its only child is the stub).
    unloaded: bool = false,
};

const Entry = union(enum) {
    ok: data.Reply(data.ArcTree),
    failed: []u8,

    fn deinit(self: *Entry, gpa: Allocator) void {
        switch (self.*) {
            .ok => |*r| r.deinit(),
            .failed => |m| gpa.free(m),
        }
    }
};

/// The state mark `trk tree` prints.
pub fn mark(state: []const u8, decision: bool) []const u8 {
    const eq = std.mem.eql;
    if (eq(u8, state, "open")) return if (decision) "[?]" else "[ ]";
    if (eq(u8, state, "done")) return "[x]";
    if (eq(u8, state, "blocked")) return "[~]";
    if (eq(u8, state, "dropped")) return "[-]";
    if (eq(u8, state, "archived")) return "[a]";
    if (eq(u8, state, "claimed") or eq(u8, state, "leased")) return "[c]";
    if (eq(u8, state, "submitted")) return "[s]";
    return "[?]";
}

fn satisfied(state: []const u8) bool {
    return std.mem.eql(u8, state, "done") or std.mem.eql(u8, state, "dropped") or std.mem.eql(u8, state, "archived");
}

fn hasTag(t: data.Task, tag: []const u8) bool {
    for (t.tags) |x| if (std.mem.eql(u8, x, tag)) return true;
    return false;
}

/// A parent arc other than itself: an arc's own `arcs` edges include the arc itself (a root is a
/// member of itself), so "has no arcs" is never the test for a root.
fn hasParent(t: data.Task) bool {
    for (t.arcs.items) |p| if (!std.mem.eql(u8, p.id, t.id)) return true;
    return false;
}

const Progress = struct { done: usize = 0, total: usize = 0 };

pub const ArcView = struct {
    gpa: Allocator,
    store: *const data.Data,
    detail: *detail_view.Detail,

    tree: prism.TreeView,
    status: prism.TextBlock,
    page_kids: [2]*prism.Control,
    page: prism.Grid,

    /// The nodes and what they stand for; double-buffered like the list's rows. The TreeView holds
    /// `roots` (in `gen[front]`) and its own flattened rows, which point into those nodes.
    gen: [2]std.heap.ArenaAllocator,
    front: u1 = 0,
    metas: std.AutoHashMapUnmanaged(*const prism.TreeNode, Meta) = .empty,

    /// The last `list` reply, and what is derived from it (all borrow its memory).
    index: ?data.Reply(data.TaskList) = null,
    tasks: std.StringHashMapUnmanaged(*const data.Task) = .empty,
    progress: std.StringHashMapUnmanaged(Progress) = .empty,
    /// Arcs with no parent arc, in list order.
    root_ids: std.ArrayList([]const u8) = .empty,

    /// Loaded `tree` replies by arc id (keys gpa-owned).
    loaded: std.StringHashMapUnmanaged(Entry) = .empty,
    /// Path keys of the expanded nodes (gpa-owned), carried across rebuilds.
    expanded: std.StringHashMapUnmanaged(void) = .empty,

    /// The id last shown in the detail pane from this tree.
    shown: ?[]u8 = null,
    built: bool = false,
    /// True while the Arcs tab is the visible one; a store change while hidden only sets `stale`.
    active: bool = false,
    stale: bool = true,
    /// Nodes in loaded trees that did not decode, and compacted-member entries (schema drift).
    undecodable: usize = 0,
    status_buf: [160]u8 = undefined,
    /// How many `tree` loads and `list` queries ran (tests watch that filter edits do not re-query).
    queries: usize = 0,
    /// Test hook: fail the next `tree` load with this.
    fail_load: ?anyerror = null,

    tree_key: *const fn (*prism.Control, u21) bool,

    const page_cols = [_]prism.Track{.{ .star = 1 }};
    const page_rows = [_]prism.Track{ .{ .star = 1 }, .auto };
    const page_place = [_]prism.GridPos{ .{ .row = 0 }, .{ .row = 1 } };

    pub fn create(gpa: Allocator, store: *const data.Data, detail: *detail_view.Detail) !*ArcView {
        const v = try gpa.create(ArcView);
        errdefer gpa.destroy(v);
        v.* = .{
            .gpa = gpa,
            .store = store,
            .detail = detail,
            .tree = undefined,
            .status = prism.TextBlock.init(""),
            .page_kids = undefined,
            .page = undefined,
            .gen = .{ std.heap.ArenaAllocator.init(gpa), std.heap.ArenaAllocator.init(gpa) },
            .tree_key = undefined,
        };
        errdefer for (&v.gen) |*a| a.deinit();
        v.tree = try prism.TreeView.init(gpa, &.{}); // not a generation arena: those are reset under the control
        errdefer v.tree.deinit();
        v.tree_key = v.tree.control.on_key.?;
        v.tree.control.on_key = treeKey;
        v.tree.control.ctx = v;
        v.page_kids = .{ &v.tree.control, &v.status.control };
        v.page = prism.Grid.init(&page_cols, &page_rows, &v.page_kids, &page_place);
        return v;
    }

    pub fn destroy(self: *ArcView) void {
        self.clearLoaded();
        self.loaded.deinit(self.gpa);
        self.freeExpanded();
        self.expanded.deinit(self.gpa);
        self.freeIndex();
        self.root_ids.deinit(self.gpa);
        self.tree.deinit();
        for (&self.gen) |*a| a.deinit();
        if (self.shown) |s| self.gpa.free(s);
        self.gpa.destroy(self);
    }

    pub fn root(self: *ArcView) *prism.Control {
        return &self.page.control;
    }

    // ------------------------------------------------------------ state helpers

    fn clearLoaded(self: *ArcView) void {
        var it = self.loaded.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(self.gpa);
        }
        self.loaded.clearRetainingCapacity();
    }

    fn freeExpanded(self: *ArcView) void {
        var it = self.expanded.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.expanded.clearRetainingCapacity();
    }

    fn freeIndex(self: *ArcView) void {
        if (self.index) |*r| r.deinit();
        self.index = null;
        self.tasks.deinit(self.gpa);
        self.tasks = .empty;
        self.progress.deinit(self.gpa);
        self.progress = .empty;
    }

    /// The node under the tree cursor, or null on an empty tree.
    pub fn selected(self: *const ArcView) ?*const Meta {
        if (self.tree.rows.len == 0) return null;
        const node = self.tree.rows[@min(self.tree.cursor, self.tree.rows.len - 1)].node;
        return self.metas.getPtr(node);
    }

    /// The tree's visible rows as the user sees them, for tests: label per row.
    pub fn rowCount(self: *const ArcView) usize {
        return self.tree.rows.len;
    }

    // ------------------------------------------------------------ queries

    /// Re-query the arc index and every loaded arc's tree, then rebuild the nodes (expansion and the
    /// selection kept by path). A refused or undecodable `list` keeps the old tree and says why in
    /// the status line.
    pub fn refresh(self: *ArcView) !void {
        const gpa = self.gpa;
        self.queries += 1;
        var reply = try self.store.arcIndex();
        var committed = false;
        errdefer if (!committed) reply.deinit();
        if (reply.refusal()) |r| {
            self.setStatus(@import("list_view.zig").firstLine(r));
            reply.deinit();
            return;
        }
        const rows = reply.value().?.tasks;

        // Derived maps (borrowing `reply`), built whole before anything is replaced.
        var tasks: std.StringHashMapUnmanaged(*const data.Task) = .empty;
        errdefer if (!committed) tasks.deinit(gpa);
        var progress: std.StringHashMapUnmanaged(Progress) = .empty;
        errdefer if (!committed) progress.deinit(gpa);
        var roots: std.ArrayList([]const u8) = .empty;
        errdefer if (!committed) roots.deinit(gpa);
        for (rows) |*t| {
            try tasks.put(gpa, t.id, t);
            if (t.arc and !hasParent(t.*)) try roots.append(gpa, t.id);
            const parked = hasTag(t.*, "parked");
            for (t.arcs.items) |p| {
                if (std.mem.eql(u8, p.id, t.id)) continue; // an arc lists itself
                if (parked) continue;
                const gop = try progress.getOrPut(gpa, p.id);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.total += 1;
                if (satisfied(t.state)) gop.value_ptr.done += 1;
            }
        }

        // Every loaded arc's tree again (the store changed); one that is no longer an arc is dropped.
        var fresh: std.ArrayList(struct { id: []u8, e: Entry }) = .empty;
        defer {
            for (fresh.items) |*f| {
                gpa.free(f.id);
                f.e.deinit(gpa);
            }
            fresh.deinit(gpa);
        }
        // Only arcs the user can see open (expanded, on a visible row) are re-queried; the rest go back to
        // stubs and reload when expanded (a store with 100+ arcs must not cost 1 s per arc ever opened).
        var visible: std.StringHashMapUnmanaged(void) = .empty;
        defer visible.deinit(gpa);
        for (self.tree.rows) |row| {
            const m = self.metas.getPtr(row.node) orelse continue;
            if (m.kind == .arc and !m.unloaded and row.node.expanded) try visible.put(gpa, m.id, {});
        }
        var it = self.loaded.keyIterator();
        while (it.next()) |k| {
            if (!visible.contains(k.*)) continue;
            const t = tasks.get(k.*) orelse continue;
            if (!t.arc) continue;
            const id = try gpa.dupe(u8, k.*);
            errdefer gpa.free(id);
            try fresh.ensureUnusedCapacity(gpa, 1);
            fresh.appendAssumeCapacity(.{ .id = id, .e = try self.query(id) });
        }

        // Past this point nothing fails halfway: swap everything in.
        var new_loaded: std.StringHashMapUnmanaged(Entry) = .empty;
        errdefer if (!committed) new_loaded.deinit(gpa);
        try new_loaded.ensureTotalCapacity(gpa, @intCast(fresh.items.len));
        for (fresh.items) |f| new_loaded.putAssumeCapacity(f.id, f.e);
        fresh.clearRetainingCapacity(); // ownership moved into `new_loaded`
        self.clearLoaded();
        self.loaded.deinit(gpa);
        self.loaded = new_loaded;

        committed = true;
        self.freeIndex();
        self.index = reply;
        self.tasks = tasks;
        self.progress = progress;
        self.root_ids.deinit(gpa);
        self.root_ids = roots;

        if (!self.built and self.root_ids.items.len <= auto_open) {
            for (self.root_ids.items) |id| {
                try self.ensureLoaded(id);
                try self.expandKey(id);
            }
        }
        self.stale = false;
        try self.rebuild();
        self.built = true;
    }

    /// `tree --json <id>` as a loadable entry: a refusal or undecodable reply is an entry too
    /// (shown in the tree, not retried until the next refresh).
    fn query(self: *ArcView, id: []const u8) !Entry {
        self.queries += 1;
        // A hard error (not a refusal) is an entry too, like a refusal: otherwise the node stays an expanded
        // stub and `sync` retries the load every tick. Only OutOfMemory propagates.
        const res: anyerror!data.Reply(data.ArcTree) = if (self.fail_load) |e| e else self.store.arcTree(id);
        const r = res catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return .{ .failed = try std.fmt.allocPrint(self.gpa, "{s}", .{@errorName(e)}) },
        };
        if (r.refusal()) |m| {
            var rr = r;
            defer rr.deinit();
            return .{ .failed = try self.gpa.dupe(u8, @import("list_view.zig").firstLine(m)) };
        }
        return .{ .ok = r };
    }

    fn ensureLoaded(self: *ArcView, id: []const u8) !void {
        if (self.loaded.contains(id)) return;
        const gpa = self.gpa;
        const key = try gpa.dupe(u8, id);
        errdefer gpa.free(key);
        var e = try self.query(id);
        errdefer e.deinit(gpa);
        try self.loaded.put(gpa, key, e);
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
        path: std.ArrayList([]const u8) = .empty,

        fn register(b: *Builder, dst: *prism.TreeNode, id: []const u8, key: []const u8, kind: Kind, unloaded: bool) !void {
            try b.metas.put(b.a, dst, .{ .id = id, .key = key, .kind = kind, .unloaded = unloaded });
        }

        fn childKey(b: *Builder, parent: []const u8, id: []const u8) ![]const u8 {
            return std.fmt.allocPrint(b.a, "{s}/{s}", .{ parent, id });
        }

        fn isExpanded(b: *Builder, key: []const u8) bool {
            return b.v.expanded.contains(key);
        }

        fn noteNode(b: *Builder, dst: *prism.TreeNode, parent_key: []const u8, label: []const u8, tag: []const u8) !void {
            const key = try std.fmt.allocPrint(b.a, "{s}/{s}", .{ parent_key, tag });
            dst.* = .{ .label = label };
            try b.register(dst, "", key, .note, false);
        }

        /// An arc: its label, then its own loaded content (or the stub that lets it expand).
        fn arc(b: *Builder, dst: *prism.TreeNode, id: []const u8, short: []const u8, title: []const u8, state: []const u8, key: []const u8) anyerror!void {
            const gpa_id = try b.a.dupe(u8, id);
            const p = b.v.progress.get(id) orelse Progress{};
            const tail = if (satisfied(state) and !std.mem.eql(u8, state, "dropped"))
                "(complete)"
            else if (p.done == p.total)
                "(drained)"
            else
                try std.fmt.allocPrint(b.a, "({d}/{d})", .{ p.done, p.total });
            const label = try std.fmt.allocPrint(b.a, "{s} {s} {s} {s}", .{ mark(state, false), short, tail, title });
            dst.* = .{ .label = label, .expanded = b.isExpanded(key) };

            for (b.path.items) |anc| if (std.mem.eql(u8, anc, id)) {
                dst.label = try std.fmt.allocPrint(b.a, "{s}  (cycle)", .{label});
                dst.expanded = false;
                try b.register(dst, gpa_id, key, .arc, false);
                return;
            };
            if (b.path.items.len >= max_depth) {
                try b.register(dst, gpa_id, key, .arc, false);
                return;
            }
            const entry = b.v.loaded.getPtr(id) orelse {
                const kids = try b.a.alloc(prism.TreeNode, 1);
                try b.noteNode(&kids[0], key, "...  (expand to load)", "stub");
                dst.children = kids;
                try b.register(dst, gpa_id, key, .arc, true);
                return;
            };
            try b.register(dst, gpa_id, key, .arc, false);
            switch (entry.*) {
                .failed => |m| {
                    const kids = try b.a.alloc(prism.TreeNode, 1);
                    try b.noteNode(&kids[0], key, try std.fmt.allocPrint(b.a, "(could not load: {s})", .{m}), "failed");
                    dst.children = kids;
                },
                .ok => |*r| {
                    const t = r.value().?;
                    const bad = t.root.skippedTotal() + t.compacted_skipped;
                    const n = t.root.children.len + t.compacted.len + @intFromBool(bad != 0);
                    const kids = try b.a.alloc(prism.TreeNode, n);
                    dst.children = kids;
                    try b.path.append(b.a, id);
                    defer _ = b.path.pop();
                    var i: usize = 0;
                    for (t.root.children) |c| {
                        try b.node(&kids[i], c, key);
                        i += 1;
                    }
                    for (t.compacted) |c| {
                        const cid = try b.a.dupe(u8, c.id);
                        const ckey = try std.fmt.allocPrint(b.a, "{s}/gc:{s}", .{ key, c.id });
                        const lbl = try std.fmt.allocPrint(b.a, "[gc] {s} {s}  (was {s})", .{
                            c.short orelse c.id[0..@min(c.id.len, 9)],
                            if (c.title.len != 0) c.title else "(title not recorded)",
                            if (c.was.len != 0) c.was else "?",
                        });
                        kids[i] = .{ .label = lbl };
                        try b.register(&kids[i], cid, ckey, .compacted, false);
                        i += 1;
                    }
                    if (bad != 0) {
                        try b.noteNode(&kids[i], key, try std.fmt.allocPrint(b.a, "(+{d} undecodable)", .{bad}), "bad");
                    }
                },
            }
        }

        /// A node of a `tree` reply (below the root): an arc, or a task with its prereqs under it.
        fn node(b: *Builder, dst: *prism.TreeNode, n: data.TreeNode, parent_key: []const u8) anyerror!void {
            const key = try b.childKey(parent_key, n.id);
            const info = b.v.tasks.get(n.id);
            if (info != null and info.?.arc) {
                if (n.seen) {
                    dst.* = .{ .label = try std.fmt.allocPrint(b.a, "{s} {s} {s}  (seen)", .{ mark(n.state, false), n.short, n.title }) };
                    try b.register(dst, try b.a.dupe(u8, n.id), key, .arc, false);
                    return;
                }
                return b.arc(dst, n.id, n.short, n.title, n.state, key);
            }
            const decision = info != null and info.?.decision;
            const label = try std.fmt.allocPrint(b.a, "{s} {s} {s}{s}", .{ mark(n.state, decision), n.short, n.title, if (n.seen) "  (seen)" else "" });
            dst.* = .{ .label = label, .expanded = b.isExpanded(key) };
            try b.register(dst, try b.a.dupe(u8, n.id), key, .task, false);
            if (n.seen or n.children.len == 0) return;
            const kids = try b.a.alloc(prism.TreeNode, n.children.len);
            dst.children = kids;
            for (n.children, 0..) |c, i| try b.node(&kids[i], c, key);
        }
    };

    /// Build the nodes for the current index and loaded trees into the spare arena and swap them in.
    /// Expansion is read back from the nodes being replaced (the control toggles it in place); the
    /// cursor goes back to the node with the same path, else the same id, else stays clamped.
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

        const back = &self.gen[1 - self.front];
        _ = back.reset(.retain_capacity);
        var metas: std.AutoHashMapUnmanaged(*const prism.TreeNode, Meta) = .empty; // arena-backed: never freed on its own
        const roots = blk: {
            errdefer _ = back.reset(.retain_capacity); // building failed: the tree still points at the front
            const a = back.allocator();
            var b: Builder = .{ .v = self, .a = a, .metas = &metas };
            const rs = try a.alloc(prism.TreeNode, self.root_ids.items.len);
            for (self.root_ids.items, 0..) |id, i| {
                const t = self.tasks.get(id).?;
                try b.arc(&rs[i], id, t.short, t.title, t.state, try a.dupe(u8, id));
            }
            break :blk rs;
        };

        // Swap. From here the new nodes are the tree's; the old arena goes once the control has re-flattened.
        const old = self.front;
        self.tree.roots = roots;
        self.metas = metas;
        self.front = 1 - self.front;
        defer _ = self.gen[old].reset(.retain_capacity);
        try self.tree.rebuild();

        if (want_key) |k| {
            var found: ?usize = null;
            for (self.tree.rows, 0..) |row, i| {
                const m = self.metas.getPtr(row.node) orelse continue;
                if (std.mem.eql(u8, m.key, k)) {
                    found = i;
                    break;
                }
                if (found == null and want_id != null and m.kind != .note and std.mem.eql(u8, m.id, want_id.?)) found = i;
            }
            // A path match beats an id match: re-scan for the exact key when the id matched first.
            for (self.tree.rows, 0..) |row, i| {
                const m = self.metas.getPtr(row.node) orelse continue;
                if (std.mem.eql(u8, m.key, k)) {
                    found = i;
                    break;
                }
            }
            if (found) |i| self.tree.setCursor(i);
        }
        self.updateStatus();
    }

    fn updateStatus(self: *ArcView) void {
        var bad: usize = 0;
        var it = self.loaded.valueIterator();
        while (it.next()) |e| switch (e.*) {
            .ok => |*r| bad += r.value().?.root.skippedTotal() + r.value().?.compacted_skipped,
            .failed => {},
        };
        self.undecodable = bad;
        const idx = self.index.?.value().?;
        const m = if (idx.undecodable != 0)
            std.fmt.bufPrint(&self.status_buf, "{d} arcs, {d} roots  (+{d} undecodable rows)", .{ self.countArcs(), self.root_ids.items.len, idx.undecodable })
        else
            std.fmt.bufPrint(&self.status_buf, "{d} arcs, {d} roots, {d} loaded", .{ self.countArcs(), self.root_ids.items.len, self.loaded.count() });
        self.setStatus(m catch "");
    }

    fn countArcs(self: *const ArcView) usize {
        var n: usize = 0;
        for (self.index.?.value().?.tasks) |t| {
            if (t.arc) n += 1;
        }
        return n;
    }

    fn setStatus(self: *ArcView, msg: []const u8) void {
        const m = msg[0..@min(msg.len, self.status_buf.len)];
        if (@intFromPtr(m.ptr) != @intFromPtr(&self.status_buf)) @memcpy(self.status_buf[0..m.len], m);
        self.status.text = self.status_buf[0..m.len];
        self.status.control.invalidate(.measure);
    }

    // ------------------------------------------------------------ following

    /// Load every arc the user expanded that is still a stub, then (once the tree is settled) show the
    /// selected node in the detail pane when it is a different one from the last shown.
    pub fn sync(self: *ArcView) !void {
        if (!self.built) return;
        var rounds: usize = 0;
        while (rounds < 8) : (rounds += 1) {
            var pending: ?[]u8 = null;
            for (self.tree.rows) |row| {
                const m = self.metas.getPtr(row.node) orelse continue;
                if (m.kind == .arc and m.unloaded and row.node.expanded) {
                    pending = try self.gpa.dupe(u8, m.id);
                    break;
                }
            }
            const id = pending orelse break;
            defer self.gpa.free(id);
            try self.ensureLoaded(id);
            try self.rebuild();
        }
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
        if (!self.built or self.stale) try self.refresh();
        if (self.shown) |s| self.gpa.free(s);
        self.shown = null; // the pane may be showing a list selection meanwhile
        try self.sync();
    }

    /// The store changed (the list view's `after_refresh` with `store_changed`): re-query when the
    /// tree is on screen, else remember to on the next activation. Never fails: a problem lands in
    /// the status line and the tree keeps its last good content.
    pub fn onStoreChanged(self: *ArcView) void {
        self.stale = true;
        if (!self.active) return;
        self.refresh() catch |e| {
            var buf: [96]u8 = undefined;
            self.setStatus(std.fmt.bufPrint(&buf, "arc refresh failed: {s}", .{@errorName(e)}) catch "arc refresh failed");
        };
        self.sync() catch {};
    }

    /// The tree's keys: arrows leave it at its ends (Up on the first row, Down on the last decline,
    /// so the host moves focus), and any key re-syncs lazy loads and the detail pane.
    fn treeKey(c: *prism.Control, key: u21) bool {
        const self: *ArcView = @ptrCast(@alignCast(c.ctx.?));
        const K = prism.KeySentinel;
        const tv = &self.tree;
        if (tv.rows.len != 0) {
            if (key == K.up and tv.cursor == 0) return false;
            if (key == K.down and tv.cursor + 1 >= tv.rows.len) return false;
        }
        const handled = self.tree_key(c, key);
        self.sync() catch {};
        return handled;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const list_view = @import("list_view.zig");
const screen_mod = @import("screen.zig");
const tracker_store = @import("tracker").Store;
const trk_cli = @import("trk_cli");
const KS = prism.KeySentinel;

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
        const s = try screen_mod.Screen.create(testing.allocator, store, v, d);
        return .{ .v = v, .d = d, .s = s };
    }

    fn deinit(self: *Rig) void {
        self.s.destroy();
        self.d.destroy();
        self.v.destroy();
    }

    fn press(self: *Rig, key: u21) void {
        _ = prism.routeLoopKey(null, .{ .f = list_view.View.hostKey, .ctx = self.v }, &self.v.ring, key, false);
    }

    fn tabTo(self: *Rig, c: *prism.Control) void {
        var guard: usize = 0;
        while (self.v.ring.focused().? != c and guard < 20) : (guard += 1) self.press('\t');
        std.debug.assert(self.v.ring.focused().? == c);
    }

    /// Focus the tab strip and move to the Arcs tab.
    fn goArcs(self: *Rig) void {
        self.tabTo(&self.s.tabs.control);
        self.press(KS.right);
        std.debug.assert(self.s.active == .arcs);
    }

    fn render(self: *Rig, w: u16, h: u16) ![]u8 {
        var surface = try prism.Surface.init(testing.allocator, w, h);
        defer surface.deinit(testing.allocator);
        var sched = prism.Scheduler.init(self.s.root());
        _ = sched.frame(&surface, .{ .x = 0, .y = 0, .w = w, .h = h });
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        try surface.dumpPlain(&out.writer);
        return out.toOwnedSlice();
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

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Run write verbs against a fixture store (the GUI itself is read-only).
fn writeVerbs(tmp: *testing.TmpDir, argvs: []const []const []const u8) !void {
    var store = tracker_store.open(testing.allocator, testing.io, tmp.dir);
    defer store.deinit();
    try store.load();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var warn: std.ArrayList(u8) = .empty;
    defer warn.deinit(testing.allocator);
    var c = trk_cli.Cli{ .gpa = testing.allocator, .io = testing.io, .store = &store, .dir = tmp.dir, .out = &out, .warn = &warn, .body_dash_reads_stdin = false };
    defer c.prereq_scratch.deinit(testing.allocator);
    for (argvs) |argv| try c.dispatch(argv);
}

fn arcFixture(tmp: *testing.TmpDir) !data.Data {
    const d = try data.fixtureStoreExtra(tmp, data.fx_arcs.log);
    try writeVerbs(tmp, &.{&.{"compact"}}); // graduates the dropped member of the drained arc
    return d;
}

test "the tree shows arcs with member progress, drained, nested arcs and graduated members" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();

    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "Tasks"));
    try testing.expect(has(dump, "Arcs"));
    // Two roots, both opened (<= auto_open). A has B, C and the nested arc: 0 of 3 satisfied.
    try testing.expect(has(dump, "[ ] 01AAAAAAA (0/3) Arc root"));
    try testing.expect(has(dump, "[ ] 01AAAAAAB First task"));
    try testing.expect(has(dump, "[ ] 01AAAAAAC Second task"));
    try testing.expect(has(dump, "(seen)")); // C is B's prereq and A's member
    // The nested arc is a collapsed node with its own progress, not yet loaded.
    try testing.expect(has(dump, "01AAAAAAF (0/1) Nested arc"));
    try testing.expect(!has(dump, "Nested member"));
    // The standalone arc: its done member satisfies it (drained), and the compacted one is marked.
    try testing.expect(has(dump, "[ ] 01AAAAAAH (drained) Drained arc"));
    try testing.expect(has(dump, "[x] 01AAAAAAI Finished member"));
    try testing.expect(has(dump, "[gc] 01AAAAAAJ Dropped member  (was dropped)"));
    try testing.expect(has(dump, "3 arcs, 2 roots"));
    // The Tasks page's own rows are not on screen.
    try testing.expect(!has(dump, "Tags"));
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
    // Three roots: nothing was opened, so the tree is three one-line arcs.
    try testing.expectEqual(@as(usize, 3), rig.s.arcs.rowCount());
    try testing.expectEqual(@as(usize, 1), rig.s.arcs.queries); // the index only
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(!has(dump, "First task"));
    try testing.expect(has(dump, "[x] 01AAAAAAH (complete) Drained arc")); // its own state is done
    try testing.expect(has(dump, "[ ] 01AAAAAAK (drained) Third arc")); // no members: vacuously drained
    // Opening one loads it on demand.
    rig.tabTo(&rig.s.arcs.tree.control);
    rig.press(KS.right);
    try testing.expectEqual(@as(usize, 2), rig.s.arcs.queries);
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
    // Cursor starts on the first root; the pane shows it (an arc root is not in the list).
    try testing.expectEqualStrings(data.fx.arc, rig.d.shown_id.?);
    rig.press(KS.down); // B
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
    try testing.expectEqualStrings(data.fx.b, rig.v.selectedId().?); // listed: the list cursor followed
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "01AAAAAAB  First task"));
        try testing.expect(has(dump, "body of A"));
    }
    // Down to the nested arc (not in the list): the pane shows it, the list cursor stays on C, the last listed node passed.
    rig.downTo("[ ] 01AAAAAAF");
    try testing.expectEqualStrings(data.fx_arcs.nested, rig.d.shown_id.?);
    try testing.expectEqualStrings(data.fx.c, rig.v.selectedId().?);
    // A graduated member shows its tombstone.
    rig.downTo("[gc]");
    try testing.expectEqualStrings(data.fx_arcs.gone, rig.d.shown_id.?);
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "compacted (was dropped)"));
    }
    // Back on Tasks the pane follows the list selection again.
    rig.tabTo(&rig.s.tabs.control);
    rig.press(KS.left);
    try testing.expect(rig.s.active == .tasks);
    try testing.expectEqualStrings(data.fx.c, rig.d.shown_id.?);
}

test "expanding a nested arc loads it; a live refresh keeps expansion and selection by path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;

    rig.downTo("[ ] 01AAAAAAF");
    const before_q = av.queries;
    rig.press(KS.right); // expand: the stub loads the arc
    try testing.expect(av.queries > before_q);
    rig.press(KS.right); // step into its first child
    try testing.expect(std.mem.startsWith(u8, rig.cursorLabel(), "[ ] 01AAAAAAG Nested member"));
    try testing.expectEqualStrings(data.fx_arcs.nested_member, rig.d.shown_id.?);

    // The store changes: a new member of the nested arc, and the root's progress moves.
    try writeVerbs(&tmp, &.{
        &.{ "add", "Late member", "--in", "01AAAAAAF" },
        &.{ "state", "01AAAAAAB", "done" },
    });
    // A filter edit's refresh is not a store change: the tree is not re-queried.
    const q = av.queries;
    try rig.v.refresh();
    try testing.expectEqual(q, av.queries);
    try rig.v.refreshLive();
    try testing.expect(av.queries > q);

    // Still expanded, still on the nested member, and it shows what changed.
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
    try testing.expectEqual(@as(usize, 0), av.queries); // never opened: never queried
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
    // Replace the arc root's loaded tree with one whose later children and a graduated entry are malformed.
    const json =
        \\{"id":"01AAAAAAA0000000000000000A","short":"01AAAAAAA","title":"Arc root","state":"open","children":[
        \\ {"id":"01AAAAAAB0000000000000000B","short":"01AAAAAAB","title":"First task","state":"open","children":[]},
        \\ {"id":42},"junk"],"compacted_members":[{"id":false}]}
    ;
    const parsed = try std.json.parseFromSlice(data.ArcTree, testing.allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const ent = av.loaded.getPtr(data.fx.arc).?;
    ent.deinit(testing.allocator);
    ent.* = .{ .ok = .{ .gpa = testing.allocator, .result = .{ .ok = parsed }, .warnings = try testing.allocator.dupe(u8, "") } };
    try av.rebuild();
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "[ ] 01AAAAAAB First task"));
        try testing.expect(has(dump, "(+3 undecodable)")); // two bad children and one bad graduated entry
        try testing.expect(!has(dump, "Second task")); // the real tree was replaced: only what decoded shows
    }
    try testing.expectEqual(@as(usize, 3), av.undecodable);
    // The note is text only: selecting it shows nothing new in the pane.
    rig.downTo("(+3");
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
}

test "a failed load shows why in the tree and is not retried every tick" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;
    rig.downTo("[ ] 01AAAAAAF");
    // The nested arc leaves the store between the listing and the expansion: `tree` answers
    // "compacted" (exit 2), which is a failed load here.
    try writeVerbs(&tmp, &.{ &.{ "state", "01AAAAAAG", "dropped" }, &.{ "state", "01AAAAAAF", "dropped" }, &.{"compact"} });
    rig.press(KS.right);
    {
        const dump = try rig.render(100, 30);
        defer testing.allocator.free(dump);
        try testing.expect(has(dump, "(could not load:"));
    }
    const q = av.queries;
    try av.sync();
    try av.sync();
    try testing.expectEqual(q, av.queries);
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
    try testing.expect(has(dump, "[gc] 01AAAAAAJ Dropped member"));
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
    try testing.expect(has(dump, "arcs,"));
}

test "Tab skips the hidden page's controls; Up at the first row leaves the tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.press('\t'); // tab strip -> tree
    try testing.expect(rig.v.ring.focused().? == &rig.s.arcs.tree.control);
    rig.press('\t'); // -> the pane's body, never a filter on the hidden Tasks page
    try testing.expect(rig.v.ring.focused().? == &rig.d.body.control);
    rig.press('\t');
    rig.press('\t'); // -> the tab strip again
    try testing.expect(rig.v.ring.focused().? == &rig.s.tabs.control);
    rig.press('\t');
    try testing.expectEqual(@as(usize, 0), rig.s.arcs.tree.cursor);
    rig.press(KS.up); // declined at the first row: the host moves focus back to the strip
    try testing.expect(rig.v.ring.focused().? == &rig.s.tabs.control);
}

test "a hard load error is recorded like a refusal and not retried every tick" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;
    rig.downTo("[ ] 01AAAAAAF");
    av.fail_load = error.AccessDenied;
    rig.press(KS.right);
    const q = av.queries;
    try av.sync();
    try av.sync();
    try av.sync();
    try testing.expectEqual(q, av.queries);
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "(could not load: AccessDenied)"));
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
    // B leaves the list (the default filter is open work), so the list's own selection moves.
    try writeVerbs(&tmp, &.{&.{ "state", "01AAAAAAB", "done" }});
    try rig.v.refreshLive();
    try rig.s.sync();
    try testing.expectEqualStrings(data.fx.b, rig.d.shown_id.?);
    try testing.expectEqualStrings(data.fx.b, rig.s.arcs.selected().?.id);
    const dump = try rig.render(100, 30);
    defer testing.allocator.free(dump);
    try testing.expect(has(dump, "01AAAAAAB  First task"));
    // Back on Tasks the pane follows the list again.
    rig.tabTo(&rig.s.tabs.control);
    rig.press(KS.left);
    try testing.expect(rig.d.shown_id != null and !std.mem.eql(u8, rig.d.shown_id.?, data.fx.b));
}

test "a refresh re-queries only arcs that are open on screen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try arcFixture(&tmp);
    var rig = try Rig.init(&store);
    defer rig.deinit();
    rig.goArcs();
    rig.tabTo(&rig.s.arcs.tree.control);
    const av = rig.s.arcs;
    rig.downTo("[ ] 01AAAAAAF");
    rig.press(KS.right); // load the nested arc
    try testing.expectEqual(@as(usize, 3), av.loaded.count()); // two auto-opened roots + it
    // Collapse the first root: the nested arc is now hidden.
    while (rig.cursorLabel().len == 0 or !std.mem.startsWith(u8, rig.cursorLabel(), "[ ] 01AAAAAAA")) rig.press(KS.up);
    rig.press(KS.left);
    const q = av.queries;
    try rig.v.refreshLive();
    // The index, plus only the drained root (still open on screen); A (collapsed) and F (hidden) went back to stubs.
    try testing.expectEqual(q + 2, av.queries);
    try testing.expectEqual(@as(usize, 1), av.loaded.count());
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
