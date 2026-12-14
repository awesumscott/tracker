// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! trk-gui — one prism tree over the trk store, presented as a TUI
//! (`--mode terminal`, the default) or native Win32 widgets (`--mode native`,
//! Windows only). Reads go through `Cli.dispatch`, as the MCP server's do.
//!
//! Flags: `--mode terminal|native` (prism's), `--tree main|<path>` (the store
//! to browse, as `trk --tree`; default: walk up from the cwd), `--mouse` (terminal mouse reporting; off by
//! default because it takes the terminal's own text selection).

const std = @import("std");
const prism = @import("prism");
const prism_app = @import("prism_app");
const data = @import("data.zig");
const list_view = @import("list_view.zig");
const detail_view = @import("detail_view.zig");
const watch = @import("watch.zig");
const arc_view = @import("arc_view.zig");
const screen_mod = @import("screen.zig");
const copy = @import("copy.zig");
const double_arena = @import("double_arena.zig");

test {
    _ = copy;
    _ = double_arena;
    _ = data;
    _ = list_view;
    _ = detail_view;
    _ = watch;
    _ = arc_view;
    _ = screen_mod;
}

/// `buildTree` takes no user context, so the one view and its store live here.
var store: data.Data = undefined;
var view: *list_view.View = undefined; // created in main, before runApp, so its ring can be passed in Options
var detail: *detail_view.Detail = undefined; // the detail pane (under the tabs)
var screen: *screen_mod.Screen = undefined; // the whole window: tabs (list | arc tree) over the pane

fn buildTree(alloc: std.mem.Allocator) anyerror!*prism.Control {
    _ = alloc;
    return screen.root();
}

fn refreshView(ctx: ?*anyopaque, live: bool) anyerror!void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    return if (live) v.refreshLive() else v.refresh();
}

/// The loop's tick: poll the store, then follow the tab, the arc tree's lazy loads and the selection
/// a pointer changed without a key (a native click reaches `setRowCursor`/`selectTab`, not `on_keystroke`).
fn onTick(ctx: ?*anyopaque, tick: prism.Tick) void {
    screen.noteMoves(); // before the poll: a refresh re-baselines the selection and would hide a native move
    watch.Watcher.onTick(ctx, tick);
    screen.sync() catch {};
}

fn noteView(ctx: ?*anyopaque, msg: []const u8) void {
    _ = ctx;
    screen.setNote(msg);
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer it.deinit();
    _ = it.skip(); // program name
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    while (it.next()) |a| try args.append(gpa, a);

    const mouse = data.mouseArg(args.items);
    var opened = try data.open(gpa, io, args.items);
    switch (opened) {
        .fail => |msg| {
            defer opened.deinit(gpa);
            std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
            return 1;
        },
        .ok => |d| store = d,
    }
    defer store.deinit();
    // The watcher takes its identity BEFORE the first load: a write during it then reads as a change.
    var watcher = watch.Watcher.init(&store, .{ .ctx = null, .refresh = refreshView, .note = noteView });
    view = try list_view.View.create(gpa, &store);
    defer view.destroy();
    watcher.hooks.ctx = view;
    // A failed first load leaves the baseline uncommitted, so the watcher's first poll retries it.
    if (view.startup_error != null) watcher.markUnloaded();
    detail = try detail_view.Detail.create(gpa, &store, view);
    defer detail.destroy();
    if (view.startup_error) |e| detail.noteFailure(@errorName(e)) catch {};
    screen = try screen_mod.Screen.create(gpa, &store, view, detail, detail.refreshChain());
    defer screen.destroy(); // before the pane: it hands the list's hooks back
    // The screen owns `after_ctx`/`after_refresh` (the pane's hook, chained; then the tree's re-query);
    // the watcher takes the rest.
    view.hooks.ctx = &watcher;
    view.hooks.input = watch.Watcher.onInput;
    view.hooks.user_refresh = watch.Watcher.onRefreshNow;
    view.hooks.debounce = watch.Watcher.onEdit;
    // The "Copy ID" row menu, one for both views; its layer is the loop's overlay.
    const menu = try copy.Menu.create(gpa);
    defer menu.destroy(gpa);
    screen.setMenu(menu);

    try prism_app.runApp(buildTree, .{
        .mode = .terminal,
        .args = init.minimal.args,
        .width = 100,
        .height = 30,
        .title = "trk",
        .ring = &view.ring,
        .focus_items = screen.focusOrder(), // native mode installs `.ring` only when this is non-empty (the contents are not read)
        .on_keystroke = screen_mod.Screen.hostKey, // stamps every terminal key as input (a live refresh defers)
        .key_ctx = screen,
        .on_key_edge = screen_mod.Screen.hostEdge, // the split nudges: modified arrows (terminal only; prism's native modes have no host key hook)
        .key_edge_ctx = screen,
        .on_tick = onTick, // live refresh: both modes (terminal loop iteration / native 50 ms timer)
        .tick_ctx = &watcher,
        .overlay = &menu.layer, // the row context menu (right-click, Menu key, Shift+F10)
        .mouse = mouse, // terminal mode, opt-in (`--mouse`): reporting takes the terminal's text selection; native has its own mouse
        // Esc quits (the run loop's own lone-Escape quit). Ctrl+C is the copy chord, so it is NOT a quit
        // key: the loop checks quit_keys before any control. Not `q` either, which would quit from inside
        // a filter field.
        .quit_keys = &.{},
    });
    return 0;
}
