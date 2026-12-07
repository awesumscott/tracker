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
const tracker = @import("tracker");

/// Where a copy reports ("copied 01M8...", or why not): the view's status line.
pub const Notify = struct {
    ctx: ?*anyopaque,
    f: *const fn (ctx: ?*anyopaque, msg: []const u8) void,

    pub fn say(self: Notify, msg: []const u8) void {
        self.f(self.ctx, msg);
    }
};

/// The longest id a menu keeps: a task id is a ULID.
pub const max_id = tracker.ulid.len;

/// Put `id` on the OS clipboard and say what happened. Never copies a partial or empty id. The wording follows
/// prism's result: `.ok` is a confirmed native copy, `.sent` an escape nothing can confirm (the terminal's OSC 52,
/// which legacy conhost and tmux without `set-clipboard` drop silently), so it never claims "copied".
pub fn copyId(id: []const u8, notify: Notify) void {
    var buf: [max_id + 48]u8 = undefined;
    if (id.len == 0 or id.len > max_id) return notify.say("nothing to copy");
    const msg = switch (prism.clipboard.setText(id)) {
        .ok => std.mem.print(&buf, "copied {s}", .{id}) catch "copied",
        .sent => std.mem.print(&buf, "sent {s} to the terminal clipboard (OSC 52)", .{id}) catch "sent to the terminal clipboard (OSC 52)",
        .unsupported => "copy unavailable: this host has no clipboard",
        .failed => "copy failed",
    };
    notify.say(msg);
}

/// The one-row "Copy ID" menu and the overlay layer it floats in.
///
/// Dismissal is prism's: the menu closes on Escape and on a fired row, and its overlay entry is flagged
/// `dismiss_on_outside`, so the `PointerRouter` (terminal with `--mouse`) closes it on a press that misses it
/// and consumes that press. What prism does not know is ours: `guard` closes the menu when the row it was
/// opened for is no longer the selected one (a refresh, a tab change) or the surface was resized.
pub const Menu = struct {
    /// `Options.overlay`: the layer the menu is pushed into.
    layer: prism.OverlayLayer = .{},
    menu: prism.ContextMenu,
    items: [1]prism.ContextMenuItem,
    id_buf: [max_id]u8 = undefined,
    id_len: usize = 0,
    notify: ?Notify = null,
    /// The layer bounds at open time; a change closes the menu, so a terminal that shrank under a
    /// keyboard-opened menu cannot leave it as the key owner off-screen.
    open_size: ?prism.Size = null,

    /// Heap, so the menu's pointers into its own item row stay valid.
    pub fn create(gpa: Allocator) !*Menu {
        const m = try gpa.create(Menu);
        m.* = .{ .menu = undefined, .items = undefined };
        m.items = .{.{ .menu_item = .{ .label = "Copy &ID", .action = onCopy, .ctx = m } }};
        m.menu = prism.ContextMenu.init(&m.items);
        return m;
    }

    pub fn isOpen(self: *const Menu) bool {
        return self.layer.contains(&self.menu.control);
    }

    /// Close the open menu when its target is no longer what the user is looking at: `selected` is the id
    /// the active view has selected now (null: none), and the menu was opened for `current()`. Also closes a
    /// menu whose surface was resized. Cheap; the host calls it every tick.
    pub fn guard(self: *Menu, selected: ?[]const u8) void {
        if (!self.isOpen()) return;
        const cur = selected orelse return self.close();
        if (!std.mem.eql(u8, cur, self.current())) return self.close();
        if (self.open_size == null) self.open_size = self.layer.bounds; // opened before bounds were known
        if (self.open_size) |was| if (self.layer.bounds) |b| {
            if (b.w != was.w or b.h != was.h) self.close();
        };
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
        _ = self.layer.remove(&self.menu.control);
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
        const bounds: prism.Size = self.layer.bounds orelse .{ .w = 0xFFFF, .h = 0xFFFF };
        self.open_size = self.layer.bounds;
        self.menu = prism.ContextMenu.init(&self.items);
        self.menu.open(&self.layer, anchor, x, y, bounds) catch return false;
        _ = self.layer.setDismissOnOutside(&self.menu.control, true);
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
    try testing.expect(m.isOpen());
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", m.current());

    // The only row is Enter-activated through the menu's own key path, as the overlay owner would.
    try testing.expect(m.menu.control.on_key.?(&m.menu.control, '\r'));
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", clip.got());
    try testing.expectEqualStrings("copied 01M8X8EVV0123456789ABCDEF", said.text());

    try testing.expectEqual(@as(usize, 0), m.layer.count); // a fired row closes the menu

    // A second open replaces the first (one menu at a time).
    try testing.expect(m.openFor(&anchor.control, 0, 0, "01M8X8EVW0123456789ABCDEF", said.notify()));
    try testing.expect(m.openFor(&anchor.control, 0, 0, "01M8X8EVX0123456789ABCDEF", said.notify()));
    try testing.expectEqual(@as(usize, 1), m.layer.count);
    m.close();
    try testing.expect(!m.isOpen());
    try testing.expectEqual(@as(usize, 0), m.layer.count);
}

test "copyId: a confirmed copy says copied; an unconfirmed escape says sent, not copied" {
    var clip = FakeClip{ .answer = .ok };
    clip.install();
    defer clip.uninstall();
    var said = Said{};
    copyId("01M8X8EVV0123456789ABCDEF", said.notify());
    try testing.expectEqualStrings("copied 01M8X8EVV0123456789ABCDEF", said.text());
    clip.answer = .sent;
    copyId("01M8X8EVV0123456789ABCDEF", said.notify());
    try testing.expectEqualStrings("sent 01M8X8EVV0123456789ABCDEF to the terminal clipboard (OSC 52)", said.text());
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", clip.got());
    clip.answer = .failed; // a refusal is still a refusal
    copyId("01M8X8EVV0123456789ABCDEF", said.notify());
    try testing.expectEqualStrings("copy failed", said.text());
}

/// A menu in a 30x8 terminal-with-mouse scene: an anchor root, the layer composited once so the entries
/// are arranged (hit-testable), and a router over both.
const Scene = struct {
    anchor: prism.TextBlock = prism.TextBlock.init("x"),
    surface: prism.Surface = undefined,
    router: prism.PointerRouter = .{ .buttonless_motion = false },
    menu: *Menu = undefined,
    said: Said = .{},

    fn init(self: *Scene) !void {
        self.menu = try Menu.create(testing.allocator);
        self.menu.layer.bounds = .{ .w = 30, .h = 8 };
        self.surface = try prism.Surface.init(testing.allocator, 30, 8);
        _ = self.anchor.control.measure(.{ .w = 30, .h = 8 }, prism.layout.cell);
        self.anchor.control.arrange(.{ .x = 0, .y = 0, .w = 30, .h = 8 });
    }

    fn deinit(self: *Scene) void {
        self.surface.deinit(testing.allocator);
        self.menu.destroy(testing.allocator);
    }

    fn open(self: *Scene, id: []const u8) !void {
        try testing.expect(self.menu.openFor(&self.anchor.control, 4, 2, id, self.said.notify()));
        self.menu.layer.render(&self.surface, prism.layout.cell);
    }

    fn scene(self: *Scene) prism.PointerScene {
        return .{ .root = &self.anchor.control, .overlay = &self.menu.layer };
    }

    fn press(self: *Scene, x: i32, y: i32, button: prism.MouseButton) prism.PointerResult {
        const r = self.router.input(self.scene(), .{ .down = .{ .x = x, .y = y, .button = button } });
        _ = self.router.input(self.scene(), .{ .up = .{ .x = x, .y = y, .button = button } });
        return r;
    }
};

test "Menu: a press outside the menu closes it by prism's flag, taking the press" {
    var sc = Scene{};
    try sc.init();
    defer sc.deinit();
    try sc.open("01M8X8EVV0123456789ABCDEF");
    try testing.expectEqual(@as(usize, 1), sc.menu.layer.count); // the menu alone: no scrim under it
    try testing.expect(sc.menu.layer.dismissesOnOutside(&sc.menu.menu.control));

    const r = sc.press(25, 6, .primary); // far from the menu
    try testing.expect(r.consumed);
    try testing.expect(!sc.menu.isOpen());
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);

    // Any button dismisses, not just the primary.
    try sc.open("01M8X8EVV0123456789ABCDEF");
    _ = sc.press(1, 7, .secondary);
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);

    // A press after it is closed is no longer eaten.
    try testing.expect(!sc.press(25, 6, .primary).consumed);
}

test "Menu: clicking the Copy ID row through the router copies the id and closes the menu" {
    var sc = Scene{};
    try sc.init();
    defer sc.deinit();
    var clip = FakeClip{ .answer = .sent };
    clip.install();
    defer clip.uninstall();
    try sc.open("01M8X8EVV0123456789ABCDEF");
    const rect = sc.menu.menu.control.rect;
    _ = sc.press(@as(i32, rect.x) + 2, @as(i32, rect.y) + 1, .primary); // the one row, inside the border
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", clip.got());
    try testing.expectEqualStrings("sent 01M8X8EVV0123456789ABCDEF to the terminal clipboard (OSC 52)", sc.said.text());
    try testing.expect(!sc.menu.isOpen());

    // A press on the border fires nothing and keeps the menu.
    clip.calls = 0;
    try sc.open("01M8X8EVV0123456789ABCDEF");
    const r2 = sc.menu.menu.control.rect;
    _ = sc.press(@as(i32, r2.x), @as(i32, r2.y), .primary);
    try testing.expectEqual(@as(usize, 0), clip.calls);
    try testing.expect(sc.menu.isOpen());
}

test "Menu: the menu's own Escape and Enter close it" {
    var sc = Scene{};
    try sc.init();
    defer sc.deinit();
    var clip = FakeClip{};
    clip.install();
    defer clip.uninstall();
    try sc.open("01M8X8EVV0123456789ABCDEF");
    try testing.expect(sc.menu.layer.routeKey(0x1B).?);
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);

    try sc.open("01M8X8EVV0123456789ABCDEF");
    try testing.expect(sc.menu.layer.routeKey('\r').?);
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);
    try testing.expectEqualStrings("01M8X8EVV0123456789ABCDEF", clip.got());
}

test "Menu.guard: closes when the selected id is not the menu's target, keeps it when it is" {
    var sc = Scene{};
    try sc.init();
    defer sc.deinit();
    const id = "01M8X8EVV0123456789ABCDEF";
    try sc.open(id);
    sc.menu.guard(id); // same row still selected
    try testing.expect(sc.menu.isOpen());
    sc.menu.guard("01M8X8EVW0123456789ABCDEF"); // the selection moved
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);

    try sc.open(id);
    sc.menu.guard(null); // the row vanished (a refresh emptied the view)
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);

    sc.menu.guard(null); // nothing open: a no-op
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);
}

test "Menu.guard: a resize closes the menu" {
    var sc = Scene{};
    try sc.init();
    defer sc.deinit();
    const id = "01M8X8EVV0123456789ABCDEF";
    try sc.open(id);
    sc.menu.guard(id);
    try testing.expect(sc.menu.isOpen());
    sc.menu.layer.bounds = .{ .w = 40, .h = 10 }; // the terminal was resized
    sc.menu.guard(id);
    try testing.expectEqual(@as(usize, 0), sc.menu.layer.count);
}

test "Menu.guard: a menu opened before the layer had bounds adopts them, then a resize closes it" {
    var sc = Scene{};
    try sc.init();
    defer sc.deinit();
    sc.menu.layer.bounds = null;
    const id = "01M8X8EVV0123456789ABCDEF";
    try sc.open(id);
    try testing.expect(sc.menu.open_size == null);
    sc.menu.layer.bounds = .{ .w = 30, .h = 8 }; // first layout
    sc.menu.guard(id);
    try testing.expect(sc.menu.isOpen());
    try testing.expect(sc.menu.open_size != null);
    sc.menu.layer.bounds = .{ .w = 20, .h = 8 };
    sc.menu.guard(id);
    try testing.expect(!sc.menu.isOpen());
}
