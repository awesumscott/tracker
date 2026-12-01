// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! trk-gui — one prism tree over the trk store, presented as a TUI
//! (`--mode terminal`, the default) or native Win32 widgets (`--mode native`,
//! Windows only). Reads go through `Cli.dispatch`, as the MCP server's do.
//!
//! Skeleton: shows `trk list` for the store found by walking up from cwd.

const std = @import("std");
const tracker = @import("tracker");
const trk_cli = @import("trk_cli");
const discover = @import("trk_discover");
const prism = @import("prism");
const prism_app = @import("prism_app");
const data = @import("data.zig");

test {
    _ = data;
}

/// `buildTree` takes only an allocator, so the store's text is gathered in
/// `main` first and handed over here.
var list_text: []const u8 = "";

const View = struct {
    title: prism.TextBlock,
    body: prism.TextBlock,
    stack: prism.StackPanel,
    border: prism.Border,
    kids: [2]*prism.Control,
};

fn buildTree(alloc: std.mem.Allocator) anyerror!*prism.Control {
    const v = try alloc.create(View);
    v.title = prism.TextBlock.init("trk");
    v.body = prism.TextBlock.init(list_text);
    v.body.wrap = true; // the list text is multi-line, and warnings run long
    v.kids = .{ &v.title.control, &v.body.control };
    v.stack = prism.StackPanel.init(&v.kids);
    v.border = prism.Border.init(&v.stack.control);
    return &v.border.control;
}

/// Run `argv` against the store under `dir`, the way mcp.zig does: open,
/// load, dispatch; returns the output (or the error message) as owned text.
fn dispatch(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, argv: []const []const u8) ![]u8 {
    var store = tracker.Store.open(gpa, io, dir);
    defer store.deinit();
    try store.load();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var warn: std.ArrayList(u8) = .empty;
    defer warn.deinit(gpa);
    // Load warnings (e.g. unlocked reads on a lockless share) lead the text.
    try trk_cli.appendLoadWarnings(gpa, &store, &out);
    var c = trk_cli.Cli{
        .gpa = gpa,
        .io = io,
        .store = &store,
        .dir = dir,
        .out = &out,
        .warn = &warn,
        .read_only = true, // browse-only for now
        .body_dash_reads_stdin = false,
    };
    defer c.prereq_scratch.deinit(gpa);
    c.dispatch(argv) catch {};
    return out.toOwnedSlice(gpa);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const root = discover.findRoot(io, std.Io.Dir.cwd());
    defer if (root.owned) root.dir.close(io);
    const text = try dispatch(gpa, io, root.dir, &.{"list"});
    defer gpa.free(text);
    list_text = text;

    try prism_app.runApp(buildTree, .{
        .mode = .terminal,
        .args = init.minimal.args,
        .width = 100,
        .height = 30,
        .title = "trk",
        .quit_keys = &.{ 'q', 3 }, // Esc quits too (runApp's default is Esc only)
    });
}
