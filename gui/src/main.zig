// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! trk-gui — one prism tree over the trk store, presented as a TUI
//! (`--mode terminal`, the default) or native Win32 widgets (`--mode native`,
//! Windows only). Reads go through `Cli.dispatch`, as the MCP server's do.
//!
//! Flags: `--mode terminal|native` (prism's), `--tree main|<path>` (the store
//! to browse, as `trk --tree`; default: walk up from the cwd).

const std = @import("std");
const prism = @import("prism");
const prism_app = @import("prism_app");
const data = @import("data.zig");
const list_view = @import("list_view.zig");
const detail_view = @import("detail_view.zig");
const watch = @import("watch.zig");

test {
    _ = data;
    _ = list_view;
    _ = detail_view;
    _ = watch;
}

/// `buildTree` takes no user context, so the one view and its store live here.
var store: data.Data = undefined;
var view: *list_view.View = undefined; // created in main, before runApp, so its ring can be passed in Options
var detail: *detail_view.Detail = undefined; // the whole screen: the list over the detail pane

fn buildTree(alloc: std.mem.Allocator) anyerror!*prism.Control {
    _ = alloc;
    return detail.root();
}

fn refreshView(ctx: ?*anyopaque, live: bool) anyerror!void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    return if (live) v.refreshLive() else v.refresh();
}

/// The loop's tick: poll the store, then let the detail pane follow a selection the table
/// changed without a key (a native pointer click reaches `setRowCursor`, not `on_key`).
fn onTick(ctx: ?*anyopaque, tick: prism.Tick) void {
    watch.Watcher.onTick(ctx, tick);
    detail.sync() catch {};
}

fn noteView(ctx: ?*anyopaque, msg: []const u8) void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    v.setNote(msg);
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
    // Identity BEFORE the first load: a write during it then reads as a change.
    const seen = watch.Watcher.baseline(&store);
    view = try list_view.View.create(gpa, &store);
    defer view.destroy();
    detail = try detail_view.Detail.create(gpa, &store, view);
    defer detail.destroy();
    var watcher = watch.Watcher.init(&store, .{ .ctx = view, .refresh = refreshView, .note = noteView }, seen);
    // The detail pane owns `after_ctx`/`after_refresh`; the watcher takes the rest.
    view.hooks.ctx = &watcher;
    view.hooks.input = watch.Watcher.onInput;
    view.hooks.user_refresh = watch.Watcher.onRefreshNow;
    view.hooks.debounce = watch.Watcher.onEdit;

    try prism_app.runApp(buildTree, .{
        .mode = .terminal,
        .args = init.minimal.args,
        .width = 100,
        .height = 30,
        .title = "trk",
        .ring = &view.ring,
        .focus_items = detail.focusOrder(), // native mode installs the ring only when focus is non-empty
        .on_key = list_view.View.hostKey, // arrows drive combos/table before they move focus
        .key_ctx = view,
        .on_tick = onTick, // live refresh: both modes (terminal loop iteration / native 50 ms timer); the selection survives it in terminal mode only (prism 01M8SF097)
        .tick_ctx = &watcher,
        // Ctrl-C and Esc quit. Not `q`: the loop checks quit_keys before any control,
        // so it would quit from inside a filter field.
        .quit_keys = &.{3},
    });
    return 0;
}
