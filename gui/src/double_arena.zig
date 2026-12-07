// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Double-buffered view memory. `front` backs whatever the controls point at now; a rebuild
//! `begin`s into the other arena and `commit`s only once the control holds the new memory, so a
//! failure anywhere (`abort`) leaves the previous content intact.
//!
//! Some controls capture an allocator at `init` and allocate their items from it on every
//! `setRows`/`setItems`. `begin` takes a pointer to that slot, points it at the back arena, and
//! `abort` puts the front's back, so a view cannot forget either half.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const DoubleArena = struct {
    arenas: [2]std.heap.ArenaAllocator,
    front: u1 = 0,
    /// A build is in flight: the back arena is being filled.
    open: bool = false,
    /// The control's captured allocator being redirected, and the front allocator it held.
    slot: ?*Allocator = null,
    saved: Allocator = undefined,

    pub fn init(gpa: Allocator) DoubleArena {
        return .{ .arenas = .{ std.heap.ArenaAllocator.init(gpa), std.heap.ArenaAllocator.init(gpa) } };
    }

    pub fn deinit(self: *DoubleArena) void {
        for (&self.arenas) |*a| a.deinit();
    }

    /// The live arena's allocator: what a control is first built on.
    pub fn frontAllocator(self: *DoubleArena) Allocator {
        return self.arenas[self.front].allocator();
    }

    /// Start a build: reset the back arena and return its allocator. With `slot`, the control's
    /// captured allocator is pointed at the back arena until `commit` (kept) or `abort` (restored).
    /// A build left open (never committed or aborted) is aborted first.
    pub fn begin(self: *DoubleArena, slot: ?*Allocator) Allocator {
        self.abort();
        _ = self.arenas[1 - self.front].reset(.retain_capacity);
        const a = self.arenas[1 - self.front].allocator();
        if (slot) |s| {
            self.saved = s.*;
            s.* = a;
        }
        self.slot = slot;
        self.open = true;
        return a;
    }

    /// The control now holds only back-arena memory: flip, and free the old front.
    pub fn commit(self: *DoubleArena) void {
        std.debug.assert(self.open);
        _ = self.arenas[self.front].reset(.retain_capacity);
        self.front = 1 - self.front;
        self.open = false;
        self.slot = null;
    }

    /// Drop a build in flight (safe in an `errdefer`; a no-op once committed): the front stays
    /// live, the control's allocator goes back to it.
    pub fn abort(self: *DoubleArena) void {
        if (!self.open) return;
        if (self.slot) |s| s.* = self.saved;
        _ = self.arenas[1 - self.front].reset(.retain_capacity);
        self.open = false;
        self.slot = null;
    }
};

test "commit flips, abort keeps the front and restores the captured allocator" {
    var da = DoubleArena.init(std.testing.allocator);
    defer da.deinit();
    var slot = da.frontAllocator();
    const front0 = slot;

    const b = da.begin(&slot);
    try std.testing.expect(slot.ptr == b.ptr and slot.ptr != front0.ptr);
    const live = try front0.dupe(u8, "live");
    _ = try b.alloc(u8, 100);
    da.abort();
    try std.testing.expect(slot.ptr == front0.ptr);
    try std.testing.expectEqualStrings("live", live);
    da.abort(); // idempotent

    const b2 = da.begin(&slot);
    da.commit();
    try std.testing.expect(slot.ptr == b2.ptr);
    try std.testing.expect(da.frontAllocator().ptr == b2.ptr);
    da.abort(); // after a commit: no-op, slot stays on the new front
    try std.testing.expect(slot.ptr == b2.ptr);
}
