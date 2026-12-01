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
const watch = @import("watch.zig");

test {
    _ = data;
    _ = list_view;
    _ = watch;
}

/// `buildTree` takes no user context, so the one view and its store live here.
var store: data.Data = undefined;
var view: *list_view.View = undefined; // created in main, before runApp, so its ring can be passed in Options

fn buildTree(alloc: std.mem.Allocator) anyerror!*prism.Control {
    _ = alloc;
    return view.root();
}

fn refreshView(ctx: ?*anyopaque) anyerror!void {
    const v: *list_view.View = @ptrCast(@alignCast(ctx.?));
    return v.refresh();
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
    view = try list_view.View.create(gpa, &store);
    defer view.destroy();
    var watcher = watch.Watcher.init(&store, view, refreshView);

    try prism_app.runApp(buildTree, .{
        .mode = .terminal,
        .args = init.minimal.args,
        .width = 100,
        .height = 30,
        .title = "trk",
        .ring = &view.ring,
        .focus_items = view.focusOrder(), // native mode installs the ring only when focus is non-empty
        .on_key = list_view.View.hostKey, // arrows drive combos/table before they move focus
        .key_ctx = view,
        .on_tick = watch.Watcher.onTick, // live refresh: both modes (terminal loop iteration / native 50 ms timer)
        .tick_ctx = &watcher,
        // Ctrl-C and Esc quit. Not `q`: the loop checks quit_keys before any control,
        // so it would quit from inside a filter field.
        .quit_keys = &.{3},
    });
    return 0;
}
