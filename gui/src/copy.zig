// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Copy the selected task's full id to the OS clipboard, from a key (Ctrl+C) or a row context menu
//! ("Copy ID"), in both projections and in both views (the list's table, the arc tree).
//!
//! `copyId` is the one copy step: `prism.clipboard.setText` (win32 `CF_UNICODETEXT`, terminal OSC 52)
//! and a one-line message for the caller's status line. `Menu` owns the single overlay layer the
//! context menu is pushed into (`main` hands `Menu.layer` to `runApp` as `Options.overlay`) and the
//! one-row menu itself; a view asks it to open for a row, and the chosen row runs `copyId` and reports
//! through the notify hook the view gave.

const std = @import("std");
const Allocator = std.mem.Allocator;
const prism = @import("prism");

/// Where a copy reports ("copied 01M8...", or why not): the view's status line.
pub const Notify = struct {
    ctx: ?*anyopaque,
    f: *const fn (ctx: ?*anyopaque, msg: []const u8) void,

    pub fn say(self: Notify, msg: []const u8) void {
        self.f(self.ctx, msg);
    }
};

/// The longest id a menu keeps (a ULID is 26 bytes).
pub const max_id = 64;

/// Put `id` on the OS clipboard and say what happened. Never copies a partial or empty id.
pub fn copyId(id: []const u8, notify: Notify) void {
    var buf: [max_id + 16]u8 = undefined;
    if (id.len == 0 or id.len > max_id) return notify.say("nothing to copy");
    const msg = switch (prism.clipboard.setText(id)) {
        .ok => std.mem.print(&buf, "copied {s}", .{id}) catch "copied",
        .unsupported => "copy unavailable: this host has no clipboard",
        .failed => "copy failed",
    };
    notify.say(msg);
}

pub const Menu = struct {
    /// `Options.overlay`: the layer the menu is pushed into.
    layer: prism.OverlayLayer = .{},
    menu: prism.ContextMenu,
    items: [1]prism.ContextMenuItem,
    id_buf: [max_id]u8 = undefined,
    id_len: usize = 0,
    notify: ?Notify = null,
    is_open: bool = false,

    /// Heap, so the menu's pointers into its own item row stay valid.
    pub fn create(gpa: Allocator) !*Menu {
        const m = try gpa.create(Menu);
        m.* = .{ .menu = undefined, .items = undefined };
        m.items = .{.{ .menu_item = .{ .label = "Copy &ID", .action = onCopy, .ctx = m } }};
        m.menu = prism.ContextMenu.init(&m.items);
        return m;
    }

    pub fn destroy(self: *Menu, gpa: Allocator) void {
        self.close();
        gpa.destroy(self);
    }

    fn onCopy(ctx: ?*anyopaque) void {
        const self: *Menu = @ptrCast(@alignCast(ctx.?));
        if (self.notify) |n| copyId(self.id_buf[0..self.id_len], n);
    }

    pub fn close(self: *Menu) void {
        if (self.is_open) self.menu.close();
        self.is_open = false;
    }

    /// Open the "Copy ID" menu for `id` at `(x, y)` (the point prism's context hook reported, in the
    /// root's layout space), anchored on `anchor` (the table or tree asked about). False when `id` is
    /// empty, too long, or the overlay is full: the caller has nothing to offer.
    pub fn openFor(self: *Menu, anchor: *const prism.Control, x: u16, y: u16, id: []const u8, notify: Notify) bool {
        if (id.len == 0 or id.len > max_id) return false;
        self.close();
        @memcpy(self.id_buf[0..id.len], id);
        self.id_len = id.len;
        self.notify = notify;
        self.menu = prism.ContextMenu.init(&self.items);
        self.menu.open(&self.layer, anchor, x, y, self.layer.bounds orelse .{ .w = 0xFFFF, .h = 0xFFFF }) catch return false;
        self.is_open = true;
        return true;
    }

    /// The id the open (or last-open) menu will copy.
    pub fn current(self: *const Menu) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A clipboard sink that records what it was given.
pub const FakeClip = struct {
    text: [max_id + 8]u8 = undefined,
    len: usize = 0,
    calls: usize = 0,
    answer: prism.clipboard.Result = .ok,

    fn set(ctx: ?*anyopaque, utf8: []const u8) prism.clipboard.Result {
        const self: *FakeClip = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.len = @min(utf8.len, self.text.len);
        @memcpy(self.text[0..self.len], utf8[0..self.len]);
        return self.answer;
    }

    pub fn install(self: *FakeClip) void {
        prism.clipboard.install(.{ .ctx = self, .set = set });
    }

    pub fn uninstall(self: *FakeClip) void {
        prism.clipboard.uninstall(self);
    }

    pub fn got(self: *const FakeClip) []const u8 {
        return self.text[0..self.len];
    }
};

const Said = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,
    fn note(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *Said = @ptrCast(@alignCast(ctx.?));
        self.len = @min(msg.len, self.buf.len);
        @memcpy(self.buf[0..self.len], msg[0..self.len]);
    }
    fn notify(self: *Said) Notify {
        return .{ .ctx = self, .f = note };
    }
    fn text(self: *const Said) []const u8 {
        return self.buf[0..self.len];
    }
};

test "copyId: puts the full id on the clipboard and says so" {
    var clip = FakeClip{};
    clip.install();
    defer clip.uninstall();
    var said = Said{};
    copyId("01M8X8EVV0123456789ABCDEF", said.notify());
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", clip.got());
    try testing.expectEqualStrings("copied 01M8X8EVV0123456789ABCDEF", said.text());
}

test "copyId: no clipboard and a refused write are said, an empty id copies nothing" {
    var said = Said{};
    copyId("01AAAAAAAAAAAAAAAAAAAAAAAA", said.notify()); // nothing installed
    try testing.expect(std.mem.startsWith(u8, said.text(), "copy unavailable"));

    var clip = FakeClip{ .answer = .failed };
    clip.install();
    defer clip.uninstall();
    copyId("01AAAAAAAAAAAAAAAAAAAAAAAA", said.notify());
    try testing.expectEqualStrings("copy failed", said.text());

    clip.calls = 0;
    copyId("", said.notify());
    try testing.expectEqualStrings("nothing to copy", said.text());
    try testing.expectEqual(@as(usize, 0), clip.calls);
}

test "Menu: opens into its layer for an id, the row copies it, close empties the layer" {
    var clip = FakeClip{};
    clip.install();
    defer clip.uninstall();
    var said = Said{};
    const m = try Menu.create(testing.allocator);
    defer m.destroy(testing.allocator);
    var anchor = prism.TextBlock.init("x");

    try testing.expect(!m.openFor(&anchor.control, 1, 1, "", said.notify()));
    try testing.expect(m.openFor(&anchor.control, 3, 2, "01M8X8EVV0123456789ABCDEF", said.notify()));
    try testing.expect(m.is_open);
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", m.current());

    // The only row is Enter-activated through the menu's own key path, as the overlay owner would.
    try testing.expect(m.menu.control.on_key.?(&m.menu.control, '\r'));
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", clip.got());
    try testing.expectEqualStrings("copied 01M8X8EVV0123456789ABCDEF", said.text());

    // A second open replaces the first (one menu at a time).
    try testing.expect(m.openFor(&anchor.control, 0, 0, "01M8X8EVW0123456789ABCDEF", said.notify()));
    m.close();
    try testing.expect(!m.is_open);
}
