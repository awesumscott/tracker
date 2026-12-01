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

test {
    _ = data;
    _ = list_view;
}

/// `buildTree` and `focus_from` take no user context, so the one view and its
/// store live here.
var store: data.Data = undefined;
var view: *list_view.View = undefined;

fn buildTree(alloc: std.mem.Allocator) anyerror!*prism.Control {
    view = try list_view.View.create(alloc, &store);
    return view.root();
}

fn focusFrom(_: *prism.Control) []const *prism.Control {
    return view.focusOrder();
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

    try prism_app.runApp(buildTree, .{
        .mode = .terminal,
        .args = init.minimal.args,
        .width = 100,
        .height = 30,
        .title = "trk",
        .focus_from = focusFrom,
        .quit_keys = &.{ 'q', 3 }, // Esc quits too (runApp's default is Esc only)
    });
    return 0;
}
