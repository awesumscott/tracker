// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! JSON line codec for the event log.
//!
//! Write path: hand-rolled minimal JSON emit into an `ArrayList(u8)` — one
//! compact object per line, deterministic key order, no trailing newline (the
//! store adds it). Hand-rolling keeps us off the moving `std.json.Stringify`
//! Writer-interface surface (it churned across 0.x) and gives a stable on-disk
//! format we fully control.
//!
//! Read path: `std.json.parseFromSlice(std.json.Value, ...)` — the dynamic
//! Value tree is the stable part of std.json. We pull typed fields off it.
//!
//! Schema (one object per line). `op` is the discriminator:
//!   {"op":"add","id":"<ulid>","title":"..","body":"..","tags":["a","b"],"short":"..."|omitted,"ts":169..}
//!   {"op":"setState","id":"<ulid>","state":"open|done|blocked|dropped|archived|leased|submitted","ts":0}
//!     (state tokens are NOT the CLI names for every state — see `stateToWire`)
//!   {"op":"dep","from":"<ulid>","to":"<ulid>","ts":0}
//!   {"op":"in","task":"<ulid>","arc":"<ulid>","seq":0,"ts":0}
//!   {"op":"setPriority","id":"<ulid>","priority":0,"ts":0}
//! An `add` written by `compact` may also carry `"body_ts"` (the newest body
//! write's ts, `model.Event.add.body_ts`); absent decodes as 0 = unknown.
//! An `add` written by `compact` carries one extra key, `"wm"` (the task's
//! watermark — see `model.Event.add.wm`); the decoder ignores keys it does not
//! know, so an older binary reads such a snapshot unchanged.
//!   {"op":"tag","id":"<ulid>","tag":"...","ts":0}
//!   {"op":"docref","id":"<ulid>","doc_id":"...","section_id":"..."|null-omitted,"ts":0}
//!   {"op":"setDocPath","doc_id":"...","path":"docs/design/foo.md","ts":0}
//!   {"op":"setTitle","id":"<ulid>","title":"...","ts":0}
//!   {"op":"setBody","id":"<ulid>","body":"...","ts":0}
//!   {"op":"appendBody","id":"<ulid>","text":"...","ts":0}
//!   {"op":"setRuling","id":"<ulid>","by":"scott"|"rec-bot","cites":["<ulid>|doc#section"],"ts":0}
//!   {"op":"untag","id":"<ulid>","tag":"...","ts":0}
//!   {"op":"undep","from":"<ulid>","to":"<ulid>","ts":0}
//!   {"op":"unin","task":"<ulid>","arc":"<ulid>","ts":0}
//!   {"op":"undocref","id":"<ulid>","doc_id":"...","ts":0}
//!   {"op":"arcDeclare","id":"<ulid>","declared":true|false,"ts":0}
//!   {"op":"arcStanding","id":"<ulid>","standing":true|false,"ts":0}
//!   {"op":"setShort","id":"<ulid>","short":"...","ts":0}
//!   {"op":"release","id":"<ulid>","holder":"...","ts":0}
//!   {"op":"decisionDeclare","id":"<ulid>","declared":true|false,"ts":0}
//!   {"op":"raises","task":"<ulid>","decision":"<ulid>","ts":0}
//!   {"op":"unraises","task":"<ulid>","decision":"<ulid>","ts":0}
//! A `setState` to the lease (`"leased"`) carries `"holder":"..."`; no other
//! state writes the key, and decode ignores it on any other state.
//!
//! ts=0 is tolerated on decode (legacy lines / snapshot events). `add`'s
//! "short" is likewise optional-on-decode (absent -> null): every add event
//! written before short-id freezing existed omits it.
//!
//! Forward-compat contract for a FUTURE op (01KYT2QET, 2026-07-30): an
//! unrecognized `op` no longer hard-fails `Store.load` — it is skipped (and
//! warned about), because a single line carrying a new op must not brick
//! every not-yet-updated binary's reads. This is safe by default only because
//! every op that exists today is monotonic in the "safe to miss" direction
//! (see `Op` in model.zig / `peekUnknownOp` below); a future op whose effect
//! would NOT be safe for an old binary to silently miss must carry an
//! explicit `"breaking":true` field in its own encode() case, which routes an
//! old binary to a hard failure instead of a silent skip. Default (absent) is
//! `false` — every op below predates this contract and needs no change.

const std = @import("std");
const model = @import("model.zig");
const ulid = @import("ulid.zig");

const Event = model.Event;
const Ulid = model.Ulid;

pub const DecodeError = error{
    NotAnObject,
    MissingOp,
    UnknownOp,
    MissingField,
    BadFieldType,
    BadUlid,
    BadState,
} || std.mem.Allocator.Error;

// ----------------------------------------------------------------- state tokens

/// The on-disk token for a state. Identical to the CLI name except for the
/// lease: `State.claimed` is written `leased`, because the token `claimed` was
/// already spent — every line a pre-rename binary wrote with it means
/// `submitted`, and a long-lived branch can union-merge more of those in at any
/// time. A token that has never meant anything else keeps both readable forever.
pub fn stateToWire(st: model.State) []const u8 {
    return switch (st) {
        .claimed => "leased",
        else => st.toString(),
    };
}

/// Inverse of `stateToWire`, plus the legacy alias: `claimed` decodes as
/// `submitted`, never as the lease. An older binary meets `leased`/`submitted`
/// as `BadState` and refuses to load — loud, never a silent misread.
pub fn stateFromWire(tok: []const u8) ?model.State {
    if (std.mem.eql(u8, tok, "leased")) return .claimed;
    if (std.mem.eql(u8, tok, "claimed")) return .submitted;
    if (std.mem.eql(u8, tok, "submitted")) return .submitted;
    const st = model.State.fromString(tok) orelse return null;
    return switch (st) {
        .claimed, .submitted => unreachable, // both handled above
        else => st,
    };
}

// ----------------------------------------------------------------- encode

pub fn writeJsonString(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    try buf.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(gpa, "\\\""),
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var tmp: [6]u8 = undefined;
                const hex = std.mem.print(&tmp, "\\u{x:0>4}", .{c}) catch unreachable;
                try buf.appendSlice(gpa, hex);
            },
            else => try buf.append(gpa, c),
        }
    }
    try buf.append(gpa, '"');
}

fn writeKey(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, key: []const u8, first: *bool) !void {
    if (!first.*) try buf.append(gpa, ',');
    first.* = false;
    try writeJsonString(buf, gpa, key);
    try buf.append(gpa, ':');
}

fn writeInt(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: i64) !void {
    var tmp: [24]u8 = undefined;
    const s = std.mem.print(&tmp, "{d}", .{v}) catch unreachable;
    try buf.appendSlice(gpa, s);
}

fn writeBool(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: bool) !void {
    try buf.appendSlice(gpa, if (v) "true" else "false");
}

/// Name of the field whose bytes made the last `encode` fail with
/// `error.InvalidUtf8`, for the caller's message. A static string; thread-local
/// so concurrent encoders (tests, MCP) cannot read each other's.
pub threadlocal var invalid_utf8_field: []const u8 = "";

fn utf8Ok(field: []const u8, s: []const u8) error{InvalidUtf8}!void {
    if (std.unicode.utf8ValidateSlice(s)) return;
    invalid_utf8_field = field;
    return error.InvalidUtf8;
}

fn utf8OkAll(field: []const u8, list: []const []const u8) error{InvalidUtf8}!void {
    for (list) |s| try utf8Ok(field, s);
}

/// Every string an event carries must be valid UTF-8: std.json's scanner
/// rejects anything else, so one invalid byte on disk makes the whole store
/// unloadable. Ids are ULIDs (ASCII by construction) and need no check.
fn validateUtf8(ev: Event) error{InvalidUtf8}!void {
    switch (ev) {
        .add => |a| {
            try utf8Ok("title", a.title);
            try utf8Ok("body", a.body);
            try utf8OkAll("tag", a.tags);
            if (a.short) |s| try utf8Ok("short id", s);
        },
        .setState => |s| if (s.holder) |h| try utf8Ok("holder", h),
        .tag => |t| try utf8Ok("tag", t.tag),
        .untag => |t| try utf8Ok("tag", t.tag),
        .docref => |r| {
            try utf8Ok("doc id", r.doc_id);
            if (r.section_id) |sid| try utf8Ok("section id", sid);
        },
        .undocref => |r| try utf8Ok("doc id", r.doc_id),
        .setDocPath => |p| {
            try utf8Ok("doc id", p.doc_id);
            try utf8Ok("doc path", p.path);
        },
        .setTitle => |t| try utf8Ok("title", t.title),
        .setBody => |b| try utf8Ok("body", b.body),
        .appendBody => |b| try utf8Ok("body", b.text),
        .setRuling => |r| {
            try utf8Ok("ruling", r.by);
            try utf8OkAll("cite", r.cites);
        },
        .setShort => |s| try utf8Ok("short id", s.short),
        .release => |r| try utf8Ok("holder", r.holder),
        .dep, .in, .setPriority, .undep, .unin, .arcDeclare, .arcStanding, .decisionDeclare, .raises, .unraises => {},
    }
}

/// Encode an event as a single JSON object (no newline) appended to `buf`.
/// `error.InvalidUtf8` (field in `invalid_utf8_field`) when any string is not
/// valid UTF-8; `error.MissingField` for a lease with no holder (a lease
/// `release` could never free). Nothing is appended on either refusal.
pub fn encode(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, ev: Event) !void {
    try validateUtf8(ev);
    switch (ev) {
        .setState => |s| if (s.state == .claimed and s.holder == null) return error.MissingField,
        else => {},
    }
    var first = true;
    try buf.append(gpa, '{');
    try writeKey(buf, gpa, "op", &first);
    try writeJsonString(buf, gpa, @tagName(ev));
    switch (ev) {
        .add => |a| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, a.id.slice());
            try writeKey(buf, gpa, "title", &first);
            try writeJsonString(buf, gpa, a.title);
            try writeKey(buf, gpa, "body", &first);
            try writeJsonString(buf, gpa, a.body);
            try writeKey(buf, gpa, "tags", &first);
            try buf.append(gpa, '[');
            for (a.tags, 0..) |t, i| {
                if (i != 0) try buf.append(gpa, ',');
                try writeJsonString(buf, gpa, t);
            }
            try buf.append(gpa, ']');
            if (a.short) |s| {
                try writeKey(buf, gpa, "short", &first);
                try writeJsonString(buf, gpa, s);
            }
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, a.ts);
            // Only when set (snapshot lines), so every line the APPEND path
            // writes stays byte-identical to what it wrote before this existed.
            if (a.wm != 0) {
                try writeKey(buf, gpa, "wm", &first);
                try writeInt(buf, gpa, a.wm);
            }
            if (a.body_ts != 0) {
                try writeKey(buf, gpa, "body_ts", &first);
                try writeInt(buf, gpa, a.body_ts);
            }
        },
        .setState => |s| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, s.id.slice());
            try writeKey(buf, gpa, "state", &first);
            try writeJsonString(buf, gpa, stateToWire(s.state));
            if (s.state == .claimed) {
                if (s.holder) |h| {
                    try writeKey(buf, gpa, "holder", &first);
                    try writeJsonString(buf, gpa, h);
                }
            }
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, s.ts);
        },
        .dep => |d| {
            try writeKey(buf, gpa, "from", &first);
            try writeJsonString(buf, gpa, d.from.slice());
            try writeKey(buf, gpa, "to", &first);
            try writeJsonString(buf, gpa, d.to.slice());
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .in => |n| {
            try writeKey(buf, gpa, "task", &first);
            try writeJsonString(buf, gpa, n.task.slice());
            try writeKey(buf, gpa, "arc", &first);
            try writeJsonString(buf, gpa, n.arc.slice());
            try writeKey(buf, gpa, "seq", &first);
            try writeInt(buf, gpa, n.seq);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, n.ts);
        },
        .setPriority => |p| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, p.id.slice());
            try writeKey(buf, gpa, "priority", &first);
            try writeInt(buf, gpa, p.priority);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, p.ts);
        },
        .tag => |t| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, t.id.slice());
            try writeKey(buf, gpa, "tag", &first);
            try writeJsonString(buf, gpa, t.tag);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, t.ts);
        },
        .docref => |r| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, r.id.slice());
            try writeKey(buf, gpa, "doc_id", &first);
            try writeJsonString(buf, gpa, r.doc_id);
            if (r.section_id) |sid| {
                try writeKey(buf, gpa, "section_id", &first);
                try writeJsonString(buf, gpa, sid);
            }
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, r.ts);
        },
        .setDocPath => |p| {
            try writeKey(buf, gpa, "doc_id", &first);
            try writeJsonString(buf, gpa, p.doc_id);
            try writeKey(buf, gpa, "path", &first);
            try writeJsonString(buf, gpa, p.path);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, p.ts);
        },
        .setTitle => |t| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, t.id.slice());
            try writeKey(buf, gpa, "title", &first);
            try writeJsonString(buf, gpa, t.title);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, t.ts);
        },
        .setBody => |b| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, b.id.slice());
            try writeKey(buf, gpa, "body", &first);
            try writeJsonString(buf, gpa, b.body);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, b.ts);
        },
        .appendBody => |b| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, b.id.slice());
            try writeKey(buf, gpa, "text", &first);
            try writeJsonString(buf, gpa, b.text);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, b.ts);
        },
        .setRuling => |r| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, r.id.slice());
            try writeKey(buf, gpa, "by", &first);
            try writeJsonString(buf, gpa, r.by);
            try writeKey(buf, gpa, "cites", &first);
            try buf.append(gpa, '[');
            for (r.cites, 0..) |c, i| {
                if (i != 0) try buf.append(gpa, ',');
                try writeJsonString(buf, gpa, c);
            }
            try buf.append(gpa, ']');
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, r.ts);
        },
        .untag => |t| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, t.id.slice());
            try writeKey(buf, gpa, "tag", &first);
            try writeJsonString(buf, gpa, t.tag);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, t.ts);
        },
        .undocref => |r| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, r.id.slice());
            try writeKey(buf, gpa, "doc_id", &first);
            try writeJsonString(buf, gpa, r.doc_id);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, r.ts);
        },
        .undep => |d| {
            try writeKey(buf, gpa, "from", &first);
            try writeJsonString(buf, gpa, d.from.slice());
            try writeKey(buf, gpa, "to", &first);
            try writeJsonString(buf, gpa, d.to.slice());
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .unin => |d| {
            try writeKey(buf, gpa, "task", &first);
            try writeJsonString(buf, gpa, d.task.slice());
            try writeKey(buf, gpa, "arc", &first);
            try writeJsonString(buf, gpa, d.arc.slice());
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .arcDeclare => |d| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, d.id.slice());
            try writeKey(buf, gpa, "declared", &first);
            try writeBool(buf, gpa, d.declared);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .arcStanding => |d| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, d.id.slice());
            try writeKey(buf, gpa, "standing", &first);
            try writeBool(buf, gpa, d.standing);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .decisionDeclare => |d| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, d.id.slice());
            try writeKey(buf, gpa, "declared", &first);
            try writeBool(buf, gpa, d.declared);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .raises => |d| {
            try writeKey(buf, gpa, "task", &first);
            try writeJsonString(buf, gpa, d.task.slice());
            try writeKey(buf, gpa, "decision", &first);
            try writeJsonString(buf, gpa, d.decision.slice());
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .unraises => |d| {
            try writeKey(buf, gpa, "task", &first);
            try writeJsonString(buf, gpa, d.task.slice());
            try writeKey(buf, gpa, "decision", &first);
            try writeJsonString(buf, gpa, d.decision.slice());
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, d.ts);
        },
        .setShort => |s| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, s.id.slice());
            try writeKey(buf, gpa, "short", &first);
            try writeJsonString(buf, gpa, s.short);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, s.ts);
        },
        .release => |r| {
            try writeKey(buf, gpa, "id", &first);
            try writeJsonString(buf, gpa, r.id.slice());
            try writeKey(buf, gpa, "holder", &first);
            try writeJsonString(buf, gpa, r.holder);
            try writeKey(buf, gpa, "ts", &first);
            try writeInt(buf, gpa, r.ts);
        },
    }
    try buf.append(gpa, '}');
}

// ----------------------------------------------------------------- decode

fn getStr(obj: std.json.ObjectMap, key: []const u8) DecodeError![]const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    return switch (v) {
        .string => |s| s,
        else => error.BadFieldType,
    };
}

fn getStrDefault(obj: std.json.ObjectMap, key: []const u8, def: []const u8) []const u8 {
    const v = obj.get(key) orelse return def;
    return switch (v) {
        .string => |s| s,
        else => def,
    };
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) DecodeError!i64 {
    const v = obj.get(key) orelse return error.MissingField;
    return switch (v) {
        .integer => |i| i,
        else => error.BadFieldType,
    };
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) DecodeError!bool {
    const v = obj.get(key) orelse return error.MissingField;
    return switch (v) {
        .bool => |b| b,
        else => error.BadFieldType,
    };
}

fn getI32Default(obj: std.json.ObjectMap, key: []const u8, def: i32) DecodeError!i32 {
    if (obj.get(key) == null) return def;
    return std.math.cast(i32, try getInt(obj, key)) orelse error.BadFieldType;
}

fn getIntDefault(obj: std.json.ObjectMap, key: []const u8, def: i64) i64 {
    const v = obj.get(key) orelse return def;
    return switch (v) {
        .integer => |i| i,
        else => def,
    };
}

fn getBoolDefault(obj: std.json.ObjectMap, key: []const u8, def: bool) bool {
    const v = obj.get(key) orelse return def;
    return switch (v) {
        .bool => |b| b,
        else => def,
    };
}

fn getUlid(obj: std.json.ObjectMap, key: []const u8) DecodeError!Ulid {
    const s = try getStr(obj, key);
    return ulid.parse(s) catch error.BadUlid;
}

/// Info about a line whose `op` is not in the CURRENT binary's `Op` enum —
/// i.e. `decode` on it returned `error.UnknownOp`. Consulted ONLY on that
/// path (01KYT2QET, 2026-07-30): a single log line carrying a new op used to
/// hard-fail `Store.load` for every older binary — reads included, not just
/// writes — which is what made `trk unin` unusable on any not-yet-updated
/// checkout for hours the day it shipped. `Store.load` now SKIPS (and warns
/// about) an unrecognized op by default rather than failing the whole load.
pub const UnknownOpInfo = struct {
    /// The raw `op` string, gpa-owned (caller frees).
    op: []const u8,
    /// True iff the line explicitly opts OUT of the skip-and-warn default via
    /// a `"breaking":true` envelope field. This is the escape hatch for the
    /// hazard skip-and-warn cannot safely be blind to: skipping is safe ONLY
    /// while every op is monotonic in the direction "an old binary that
    /// never applies this op sees a MORE-connected / MORE-blocked graph than
    /// truth, never a more-satisfied one" (true of `undep`/`unin` today — an
    /// old binary that misses one just keeps an edge that should be gone,
    /// which can only under-eligible, never falsely mark something ready or
    /// done). Nothing enforces that direction for an op that doesn't exist
    /// yet. So the decision is pushed to whoever adds the NEW op, explicitly,
    /// at write time — not inferred by the reader, which cannot know a future
    /// op's semantics: if its effect would be unsafe for an old binary to
    /// silently miss (e.g. it revokes a satisfaction, or deletes a task
    /// outright rather than just an edge), the writer marks it
    /// `"breaking":true` and an old binary refuses to load past it instead of
    /// silently trusting stale, falsely-permissive state. Absent (or
    /// `false`) — the default for every op that exists today — means safe to
    /// skip.
    breaking: bool,
};

/// Peek at a line already known to carry an unrecognized `op` (i.e. `decode`
/// on it returned `error.UnknownOp`) and extract just the `op` string plus
/// the `"breaking"` envelope flag, without needing to know the unrecognized
/// op's own field shape. Re-parses the line — cheap, since this only runs on
/// the rare unknown-op fallback path, never per-line on the hot path. Returns
/// `null` only if the line somehow no longer parses as a JSON object with a
/// string `op` (shouldn't happen for a line `decode` already got as far as
/// `UnknownOp` on, but handled defensively rather than asserted).
pub fn peekUnknownOp(gpa: std.mem.Allocator, line: []const u8) !?UnknownOpInfo {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const op_str = getStr(obj, "op") catch return null;
    return .{
        .op = try gpa.dupe(u8, op_str),
        .breaking = getBoolDefault(obj, "breaking", false),
    };
}

/// Parse one JSON line into an Event. Strings in the returned Event are dup'd
/// into `gpa` (so they outlive the parse arena — the store owns the dup'd mem).
/// ts=0 (missing field) is tolerated for all variants (legacy / snapshot lines).
pub fn decode(gpa: std.mem.Allocator, line: []const u8) DecodeError!Event {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAnObject,
    };
    defer parsed.deinit();

    const root = parsed.value;
    const obj = switch (root) {
        .object => |o| o,
        else => return error.NotAnObject,
    };

    const op_str = getStr(obj, "op") catch return error.MissingOp;
    const op = std.meta.stringToEnum(model.Op, op_str) orelse return error.UnknownOp;

    switch (op) {
        .add => {
            const id = try getUlid(obj, "id");
            const title = try gpa.dupe(u8, getStrDefault(obj, "title", ""));
            errdefer gpa.free(title);
            const body = try gpa.dupe(u8, getStrDefault(obj, "body", ""));
            errdefer gpa.free(body);
            var tags: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (tags.items) |t| gpa.free(t);
                tags.deinit(gpa);
            }
            if (obj.get("tags")) |tv| switch (tv) {
                .array => |arr| {
                    for (arr.items) |item| switch (item) {
                        .string => |s| {
                            const t = try gpa.dupe(u8, s);
                            errdefer gpa.free(t);
                            try tags.append(gpa, t);
                        },
                        else => {},
                    };
                },
                else => {},
            };
            const short: ?[]const u8 = blk: {
                if (obj.get("short")) |sv| switch (sv) {
                    .string => |s| break :blk try gpa.dupe(u8, s),
                    else => {},
                };
                break :blk null;
            };
            errdefer if (short) |sh| gpa.free(sh);
            return .{ .add = .{
                .id = id,
                .title = title,
                .body = body,
                .tags = try tags.toOwnedSlice(gpa),
                .short = short,
                .ts = getIntDefault(obj, "ts", 0),
                .wm = getIntDefault(obj, "wm", 0),
                .body_ts = getIntDefault(obj, "body_ts", 0),
            } };
        },
        .setState => {
            const id = try getUlid(obj, "id");
            const st = stateFromWire(try getStr(obj, "state")) orelse return error.BadState;
            const holder: ?[]const u8 = blk: {
                if (st != .claimed) break :blk null;
                // A lease with no holder can never be released (`release`
                // matches on the holder), so it is refused here, not folded.
                break :blk try gpa.dupe(u8, try getStr(obj, "holder"));
            };
            return .{ .setState = .{ .id = id, .state = st, .holder = holder, .ts = getIntDefault(obj, "ts", 0) } };
        },
        .dep => return .{ .dep = .{
            .from = try getUlid(obj, "from"),
            .to = try getUlid(obj, "to"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .in => return .{ .in = .{
            .task = try getUlid(obj, "task"),
            .arc = try getUlid(obj, "arc"),
            .seq = try getI32Default(obj, "seq", 0),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .setPriority => return .{ .setPriority = .{
            .id = try getUlid(obj, "id"),
            .priority = std.math.cast(i32, try getInt(obj, "priority")) orelse return error.BadFieldType,
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .tag => return .{ .tag = .{
            .id = try getUlid(obj, "id"),
            .tag = try gpa.dupe(u8, try getStr(obj, "tag")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .docref => {
            const id = try getUlid(obj, "id");
            const doc_id = try gpa.dupe(u8, try getStr(obj, "doc_id"));
            errdefer gpa.free(doc_id);
            const sid: ?[]const u8 = blk: {
                if (obj.get("section_id")) |sv| switch (sv) {
                    .string => |s| break :blk try gpa.dupe(u8, s),
                    else => {},
                };
                break :blk null;
            };
            return .{ .docref = .{ .id = id, .doc_id = doc_id, .section_id = sid, .ts = getIntDefault(obj, "ts", 0) } };
        },
        .setDocPath => {
            const doc_id = try gpa.dupe(u8, try getStr(obj, "doc_id"));
            errdefer gpa.free(doc_id);
            const path = try gpa.dupe(u8, try getStr(obj, "path"));
            return .{ .setDocPath = .{ .doc_id = doc_id, .path = path, .ts = getIntDefault(obj, "ts", 0) } };
        },
        .setTitle => return .{ .setTitle = .{
            .id = try getUlid(obj, "id"),
            .title = try gpa.dupe(u8, try getStr(obj, "title")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .setBody => return .{ .setBody = .{
            .id = try getUlid(obj, "id"),
            .body = try gpa.dupe(u8, try getStr(obj, "body")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .appendBody => return .{ .appendBody = .{
            .id = try getUlid(obj, "id"),
            .text = try gpa.dupe(u8, try getStr(obj, "text")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .setRuling => {
            const id = try getUlid(obj, "id");
            const by = try gpa.dupe(u8, try getStr(obj, "by"));
            errdefer gpa.free(by);
            var cites: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (cites.items) |c| gpa.free(c);
                cites.deinit(gpa);
            }
            if (obj.get("cites")) |cv| switch (cv) {
                .array => |arr| {
                    for (arr.items) |item| switch (item) {
                        .string => |s| {
                            const c = try gpa.dupe(u8, s);
                            errdefer gpa.free(c);
                            try cites.append(gpa, c);
                        },
                        else => {},
                    };
                },
                else => {},
            };
            return .{ .setRuling = .{
                .id = id,
                .by = by,
                .cites = try cites.toOwnedSlice(gpa),
                .ts = getIntDefault(obj, "ts", 0),
            } };
        },
        .untag => return .{ .untag = .{
            .id = try getUlid(obj, "id"),
            .tag = try gpa.dupe(u8, try getStr(obj, "tag")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .undocref => return .{ .undocref = .{
            .id = try getUlid(obj, "id"),
            .doc_id = try gpa.dupe(u8, try getStr(obj, "doc_id")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .undep => return .{ .undep = .{
            .from = try getUlid(obj, "from"),
            .to = try getUlid(obj, "to"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .unin => return .{ .unin = .{
            .task = try getUlid(obj, "task"),
            .arc = try getUlid(obj, "arc"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .arcDeclare => return .{ .arcDeclare = .{
            .id = try getUlid(obj, "id"),
            .declared = try getBool(obj, "declared"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .arcStanding => return .{ .arcStanding = .{
            .id = try getUlid(obj, "id"),
            .standing = try getBool(obj, "standing"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .decisionDeclare => return .{ .decisionDeclare = .{
            .id = try getUlid(obj, "id"),
            .declared = try getBool(obj, "declared"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .raises => return .{ .raises = .{
            .task = try getUlid(obj, "task"),
            .decision = try getUlid(obj, "decision"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .unraises => return .{ .unraises = .{
            .task = try getUlid(obj, "task"),
            .decision = try getUlid(obj, "decision"),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .setShort => return .{ .setShort = .{
            .id = try getUlid(obj, "id"),
            .short = try gpa.dupe(u8, try getStr(obj, "short")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
        .release => return .{ .release = .{
            .id = try getUlid(obj, "id"),
            .holder = try gpa.dupe(u8, try getStr(obj, "holder")),
            .ts = getIntDefault(obj, "ts", 0),
        } },
    }
}

/// Release the strings `decode` dup'd into the Event. The inverse of
/// `decode`, kept beside it so a new owning field is added to both.
pub fn freeEvent(gpa: std.mem.Allocator, ev: Event) void {
    switch (ev) {
        .add => |x| {
            gpa.free(x.title);
            gpa.free(x.body);
            for (x.tags) |t| gpa.free(t);
            gpa.free(x.tags);
            if (x.short) |s| gpa.free(s);
        },
        .tag => |x| gpa.free(x.tag),
        .docref => |x| {
            gpa.free(x.doc_id);
            if (x.section_id) |s| gpa.free(s);
        },
        .setDocPath => |x| {
            gpa.free(x.doc_id);
            gpa.free(x.path);
        },
        .setTitle => |x| gpa.free(x.title),
        .setBody => |x| gpa.free(x.body),
        .appendBody => |x| gpa.free(x.text),
        .untag => |x| gpa.free(x.tag),
        .undocref => |x| gpa.free(x.doc_id),
        .setShort => |x| gpa.free(x.short),
        .setState => |x| if (x.holder) |h| gpa.free(h),
        .release => |x| gpa.free(x.holder),
        .setRuling => |x| {
            gpa.free(x.by);
            for (x.cites) |c| gpa.free(c);
            gpa.free(x.cites);
        },
        else => {},
    }
}

// ----- tests -----

const testing = std.testing;

test "encode/decode round-trip setRuling, with and without cites" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const cites = [_][]const u8{ "01ABC", "docs/x.md#sec \"q\"" };
    try encode(&buf, gpa, .{ .setRuling = .{ .id = id, .by = "rec-bot", .cites = &cites, .ts = 7 } });
    {
        const ev = try decode(gpa, buf.items);
        defer {
            gpa.free(ev.setRuling.by);
            for (ev.setRuling.cites) |c| gpa.free(c);
            gpa.free(ev.setRuling.cites);
        }
        try testing.expect(ev.setRuling.id.eql(id));
        try testing.expectEqualStrings("rec-bot", ev.setRuling.by);
        try testing.expectEqual(@as(usize, 2), ev.setRuling.cites.len);
        try testing.expectEqualStrings(cites[1], ev.setRuling.cites[1]);
        try testing.expectEqual(@as(i64, 7), ev.setRuling.ts);
    }
    // No cites key at all (a by-scott line, or a hand-written one) decodes empty.
    const bare = try gpa.print("{{\"op\":\"setRuling\",\"id\":\"{s}\",\"by\":\"scott\"}}", .{id.slice()});
    defer gpa.free(bare);
    const ev2 = try decode(gpa, bare);
    defer {
        gpa.free(ev2.setRuling.by);
        gpa.free(ev2.setRuling.cites);
    }
    try testing.expectEqualStrings("scott", ev2.setRuling.by);
    try testing.expectEqual(@as(usize, 0), ev2.setRuling.cites.len);
    // `by` is required: a ruling line with no author is malformed, not "unknown".
    const nob = try gpa.print("{{\"op\":\"setRuling\",\"id\":\"{s}\"}}", .{id.slice()});
    defer gpa.free(nob);
    try testing.expectError(error.MissingField, decode(gpa, nob));
}

test "encode/decode round-trip add" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const tags = [_][]const u8{ "alpha", "beta" };
    try encode(&buf, gpa, .{ .add = .{ .id = id, .title = "T", .body = "b\"q\"", .tags = &tags, .ts = 100 } });

    const ev = try decode(gpa, buf.items);
    defer {
        gpa.free(ev.add.title);
        gpa.free(ev.add.body);
        for (ev.add.tags) |t| gpa.free(t);
        gpa.free(ev.add.tags);
    }
    try testing.expect(ev.add.id.eql(id));
    try testing.expectEqualStrings("T", ev.add.title);
    try testing.expectEqualStrings("b\"q\"", ev.add.body); // quote escaping survived
    try testing.expectEqual(@as(usize, 2), ev.add.tags.len);
}

test "encode/decode add: body_ts is omitted when 0, round-trips when set, absent decodes as 0" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .add = .{ .id = id, .title = "T", .ts = 100 } });
    try testing.expect(std.mem.find(u8, buf.items, "body_ts") == null);
    {
        const ev = try decode(gpa, buf.items);
        defer {
            gpa.free(ev.add.title);
            gpa.free(ev.add.body);
            gpa.free(ev.add.tags);
        }
        try testing.expectEqual(@as(i64, 0), ev.add.body_ts);
    }
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .add = .{ .id = id, .title = "T", .wm = 5, .body_ts = 77 } });
    try testing.expect(std.mem.find(u8, buf.items, "\"body_ts\":77") != null);
    const ev = try decode(gpa, buf.items);
    defer {
        gpa.free(ev.add.title);
        gpa.free(ev.add.body);
        gpa.free(ev.add.tags);
    }
    try testing.expectEqual(@as(i64, 77), ev.add.body_ts);
}

test "encode/decode add: short is omitted when null, round-trips when set" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);

    // null short -> the key is absent from the line entirely.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try encode(&buf, gpa, .{ .add = .{ .id = id, .title = "T", .ts = 100 } });
        try testing.expect(std.mem.find(u8, buf.items, "\"short\"") == null);

        const ev = try decode(gpa, buf.items);
        defer {
            gpa.free(ev.add.title);
            gpa.free(ev.add.body);
            gpa.free(ev.add.tags);
        }
        try testing.expect(ev.add.short == null);
    }

    // A set short survives the round-trip byte-for-byte.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try encode(&buf, gpa, .{ .add = .{ .id = id, .title = "T", .short = "01ARZ3NDE", .ts = 100 } });

        const ev = try decode(gpa, buf.items);
        defer {
            gpa.free(ev.add.title);
            gpa.free(ev.add.body);
            gpa.free(ev.add.tags);
            gpa.free(ev.add.short.?);
        }
        try testing.expectEqualStrings("01ARZ3NDE", ev.add.short.?);
    }
}

test "encode/decode round-trip setShort" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .setShort = .{ .id = id, .short = "01ARZ3NDE", .ts = 100 } });

    const ev = try decode(gpa, buf.items);
    defer gpa.free(ev.setShort.short);
    try testing.expect(ev.setShort.id.eql(id));
    try testing.expectEqualStrings("01ARZ3NDE", ev.setShort.short);
}

test "encode/decode round-trip arcStanding" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .arcStanding = .{ .id = id, .standing = true, .ts = 100 } });

    const ev = try decode(gpa, buf.items);
    try testing.expect(ev.arcStanding.id.eql(id));
    try testing.expect(ev.arcStanding.standing);
    try testing.expectEqual(@as(i64, 100), ev.arcStanding.ts);
}

test "encode/decode round-trip unin" {
    const gpa = testing.allocator;
    const task = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    const arc = try ulid.parse(&ulid.mintAt(testing.io, 200).text);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .unin = .{ .task = task, .arc = arc, .ts = 150 } });

    const ev = try decode(gpa, buf.items);
    try testing.expect(ev.unin.task.eql(task));
    try testing.expect(ev.unin.arc.eql(arc));
    try testing.expectEqual(@as(i64, 150), ev.unin.ts);
}

test "decode rejects junk and unknown op" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotAnObject, decode(gpa, "not json"));
    try testing.expectError(error.UnknownOp, decode(gpa, "{\"op\":\"frobnicate\"}"));
    try testing.expectError(error.MissingOp, decode(gpa, "{\"id\":\"x\"}"));
}

test "encode/decode ts=0 legacy tolerance" {
    // A JSON line without a ts field (legacy format) must decode to ts=0.
    const gpa = testing.allocator;
    const line = "{\"op\":\"setState\",\"id\":\"01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"state\":\"done\"}";
    const ev = try decode(gpa, line);
    try testing.expectEqual(@as(i64, 0), ev.setState.ts);
}

test "state wire tokens: legacy `claimed` decodes as submitted; the lease round-trips as `leased`" {
    const gpa = testing.allocator;
    const legacy = "{\"op\":\"setState\",\"id\":\"01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"state\":\"claimed\",\"ts\":5}";
    try testing.expectEqual(model.State.submitted, (try decode(gpa, legacy)).setState.state);

    const id = try ulid.parse("01ARZ3NDEKTSV4RRFFQ69G5FAV");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for ([_]model.State{ .open, .done, .blocked, .dropped, .archived, .claimed, .submitted }) |st| {
        buf.clearRetainingCapacity();
        try encode(&buf, gpa, .{ .setState = .{ .id = id, .state = st, .holder = "lane-3", .ts = 1 } });
        // No state is ever WRITTEN as the spent token.
        try testing.expect(std.mem.find(u8, buf.items, "\"claimed\"") == null);
        // Only the lease carries its holder.
        try testing.expectEqual(st == .claimed, std.mem.find(u8, buf.items, "\"holder\":\"lane-3\"") != null);
        const ev = try decode(gpa, buf.items);
        try testing.expectEqual(st, ev.setState.state);
        if (ev.setState.holder) |h| {
            defer gpa.free(h);
            try testing.expectEqualStrings("lane-3", h);
        } else try testing.expect(st != .claimed);
    }
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .setState = .{ .id = id, .state = .claimed, .holder = "lane-3", .ts = 1 } });
    try testing.expect(std.mem.find(u8, buf.items, "\"state\":\"leased\"") != null);

    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .release = .{ .id = id, .holder = "lane-3", .ts = 9 } });
    const rel = try decode(gpa, buf.items);
    defer gpa.free(rel.release.holder);
    try testing.expectEqualStrings("lane-3", rel.release.holder);
    try testing.expectEqual(@as(i64, 9), rel.release.ts);
    try testing.expectError(error.BadState, decode(gpa, "{\"op\":\"setState\",\"id\":\"01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"state\":\"taken\"}"));
}

test "peekUnknownOp: extracts the op name and defaults breaking to false when absent" {
    const gpa = testing.allocator;
    const info = (try peekUnknownOp(gpa, "{\"op\":\"frobnicate\",\"id\":\"x\"}")).?;
    defer gpa.free(info.op);
    try testing.expectEqualStrings("frobnicate", info.op);
    try testing.expect(!info.breaking);
}

test "peekUnknownOp: honors an explicit \"breaking\":true envelope flag" {
    const gpa = testing.allocator;
    const info = (try peekUnknownOp(gpa, "{\"op\":\"purgeTask\",\"id\":\"x\",\"breaking\":true}")).?;
    defer gpa.free(info.op);
    try testing.expectEqualStrings("purgeTask", info.op);
    try testing.expect(info.breaking);
}

test "peekUnknownOp: an explicit \"breaking\":false is indistinguishable from absent" {
    const gpa = testing.allocator;
    const info = (try peekUnknownOp(gpa, "{\"op\":\"frobnicate\",\"breaking\":false}")).?;
    defer gpa.free(info.op);
    try testing.expect(!info.breaking);
}

test "peekUnknownOp: returns null on a line that isn't even a JSON object with a string op" {
    const gpa = testing.allocator;
    try testing.expect(try peekUnknownOp(gpa, "not json") == null);
    try testing.expect(try peekUnknownOp(gpa, "{\"id\":\"x\"}") == null); // no op field at all
}

test "encode/decode round-trip the decision ops (01M2VFV82)" {
    const gpa = testing.allocator;
    const a = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    const b = try ulid.parse(&ulid.mintAt(testing.io, 101).text);

    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try encode(&buf, gpa, .{ .decisionDeclare = .{ .id = a, .declared = true, .ts = 100 } });
        const ev = try decode(gpa, buf.items);
        try testing.expect(ev.decisionDeclare.id.eql(a));
        try testing.expect(ev.decisionDeclare.declared);
        try testing.expectEqual(@as(i64, 100), ev.decisionDeclare.ts);
        // A retraction is a distinct value, not an absent key.
        var buf2: std.ArrayList(u8) = .empty;
        defer buf2.deinit(gpa);
        try encode(&buf2, gpa, .{ .decisionDeclare = .{ .id = a, .declared = false, .ts = 100 } });
        const ev2 = try decode(gpa, buf2.items);
        try testing.expect(!ev2.decisionDeclare.declared);
    }
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try encode(&buf, gpa, .{ .raises = .{ .task = a, .decision = b, .ts = 150 } });
        // The two endpoints are named, so a swap is visible in the line itself
        // rather than being two interchangeable positional ids.
        try testing.expect(std.mem.find(u8, buf.items, "\"task\"") != null);
        try testing.expect(std.mem.find(u8, buf.items, "\"decision\"") != null);
        const ev = try decode(gpa, buf.items);
        try testing.expect(ev.raises.task.eql(a));
        try testing.expect(ev.raises.decision.eql(b));
        try testing.expectEqual(@as(i64, 150), ev.raises.ts);
    }
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try encode(&buf, gpa, .{ .unraises = .{ .task = a, .decision = b, .ts = 150 } });
        const ev = try decode(gpa, buf.items);
        try testing.expect(ev.unraises.task.eql(a));
        try testing.expect(ev.unraises.decision.eql(b));
    }

    // NOT breaking: an older binary skips these and warns. The recorded
    // consequence (design.md "Decisions") is that it would see a decision as an
    // ordinary open task and surface it in `next` — a wasted dispatch, versus
    // bricking every read of the store, which is worse.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try encode(&buf, gpa, .{ .decisionDeclare = .{ .id = a, .declared = true, .ts = 100 } });
        try testing.expect(std.mem.find(u8, buf.items, "breaking") == null);
    }
}

test "encode refuses invalid UTF-8 in every string field and appends nothing" {
    const gpa = testing.allocator;
    const id = try ulid.parse(&ulid.mintAt(testing.io, 100).text);
    const bad = "bad \xff byte";
    const bad_tags = [_][]const u8{ "ok", bad };
    const evs = [_]Event{
        .{ .add = .{ .id = id, .title = bad } },
        .{ .add = .{ .id = id, .body = bad } },
        .{ .add = .{ .id = id, .tags = &bad_tags } },
        .{ .setState = .{ .id = id, .state = .claimed, .holder = bad } },
        .{ .tag = .{ .id = id, .tag = bad } },
        .{ .untag = .{ .id = id, .tag = bad } },
        .{ .docref = .{ .id = id, .doc_id = bad } },
        .{ .docref = .{ .id = id, .doc_id = "d", .section_id = bad } },
        .{ .undocref = .{ .id = id, .doc_id = bad } },
        .{ .setDocPath = .{ .doc_id = bad, .path = "p" } },
        .{ .setDocPath = .{ .doc_id = "d", .path = bad } },
        .{ .setTitle = .{ .id = id, .title = bad } },
        .{ .setBody = .{ .id = id, .body = bad } },
        .{ .appendBody = .{ .id = id, .text = bad } },
        .{ .setRuling = .{ .id = id, .by = bad, .cites = &.{} } },
        .{ .setRuling = .{ .id = id, .by = "x", .cites = &bad_tags } },
        .{ .setShort = .{ .id = id, .short = bad } },
        .{ .release = .{ .id = id, .holder = bad } },
    };
    for (evs) |ev| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try testing.expectError(error.InvalidUtf8, encode(&buf, gpa, ev));
        try testing.expectEqual(@as(usize, 0), buf.items.len);
        try testing.expect(invalid_utf8_field.len > 0);
    }
    // Valid multibyte text is untouched.
    var ok: std.ArrayList(u8) = .empty;
    defer ok.deinit(gpa);
    try encode(&ok, gpa, .{ .add = .{ .id = id, .title = "caf\u{e9} \u{1f600}" } });
}

test "decode rejects out-of-range integers instead of panicking" {
    const gpa = testing.allocator;
    const id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    try testing.expectError(error.BadFieldType, decode(gpa, "{\"op\":\"setPriority\",\"id\":\"" ++ id ++ "\",\"priority\":5000000000}"));
    try testing.expectError(error.BadFieldType, decode(gpa, "{\"op\":\"setPriority\",\"id\":\"" ++ id ++ "\",\"priority\":-5000000000}"));
    try testing.expectError(error.BadFieldType, decode(gpa, "{\"op\":\"in\",\"task\":\"" ++ id ++ "\",\"arc\":\"" ++ id ++ "\",\"seq\":5000000000}"));
    try testing.expectError(error.BadFieldType, decode(gpa, "{\"op\":\"setPriority\",\"id\":\"" ++ id ++ "\",\"priority\":\"3\"}"));
}

test "decode requires the semantic fields: no default priority/declared/standing" {
    const gpa = testing.allocator;
    const id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"arcDeclare\",\"id\":\"" ++ id ++ "\"}"));
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"decisionDeclare\",\"id\":\"" ++ id ++ "\"}"));
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"arcStanding\",\"id\":\"" ++ id ++ "\"}"));
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"setPriority\",\"id\":\"" ++ id ++ "\"}"));
    try testing.expectError(error.BadFieldType, decode(gpa, "{\"op\":\"arcDeclare\",\"id\":\"" ++ id ++ "\",\"declared\":\"yes\"}"));
    // The documented legacy tolerances stay: no ts, no seq.
    const ev = try decode(gpa, "{\"op\":\"in\",\"task\":\"" ++ id ++ "\",\"arc\":\"" ++ id ++ "\"}");
    try testing.expectEqual(@as(i32, 0), ev.in.seq);
}

test "a lease without a holder is refused by decode and by encode" {
    const gpa = testing.allocator;
    const id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"setState\",\"id\":\"" ++ id ++ "\",\"state\":\"leased\"}"));
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try testing.expectError(error.MissingField, encode(&buf, gpa, .{ .setState = .{ .id = try ulid.parse(id), .state = .claimed } }));
    try testing.expectEqual(@as(usize, 0), buf.items.len);
}

test "decode failing midway frees what it already dup'd" {
    const gpa = testing.allocator; // leak-checked
    const id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"setDocPath\",\"doc_id\":\"d\"}"));
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"docref\",\"id\":\"" ++ id ++ "\"}"));
    try testing.expectError(error.MissingField, decode(gpa, "{\"op\":\"setState\",\"id\":\"" ++ id ++ "\",\"state\":\"leased\"}"));
}

test "decode surfaces OutOfMemory as OutOfMemory, never as a corrupt line" {
    const line = "{\"op\":\"add\",\"id\":\"01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"title\":\"t\",\"body\":\"b\",\"tags\":[\"x\",\"y\"],\"short\":\"01ARZ3\"}";
    var saw_oom = false;
    var fail_at: usize = 0;
    while (fail_at < 200) : (fail_at += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        if (decode(fa.allocator(), line)) |ev| {
            freeEvent(fa.allocator(), ev);
            break;
        } else |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            saw_oom = true;
        }
        if (peekUnknownOp(fa.allocator(), "{\"op\":\"zzz\"}")) |info| {
            if (info) |i| fa.allocator().free(i.op);
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    try testing.expect(saw_oom);
}
