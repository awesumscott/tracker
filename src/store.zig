// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The Store: in-memory task graph folded from an append-only JSONL event log,
//! plus the queries (`membersOf`, `arcsOf`, `isArc`, `arcless`, `next`) and the
//! write/atomic-write helpers.
//!
//! Layout under the store dir (overridable — tests pass a tmp dir):
//!   <dir>/.tracker/snapshot.jsonl   optional full-state baseline (written by `compact`)
//!   <dir>/.tracker/log.jsonl        the append-only event log
//!
//! Load = fold: replay snapshot (if any) in file order, then the log sorted by
//! (ts, file position) with byte-identical duplicate lines dropped, applying each
//! event. Append = open log, append one JSON line at end-of-file (O(1) via a
//! positional write at the current length). `compact` rewrites the whole
//! snapshot via write-temp + rename (atomic on the same filesystem).
//!
//! NOTE: the filesystem is `Io`-threaded. `Store` holds an `Io` and
//! an `Io.Dir` (the store dir) so tests can drive it against a `tmpDir` and
//! main.zig against a real cwd. No absolute paths are baked in.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const model = @import("model.zig");
const ulid = @import("ulid.zig");
const codec = @import("json_codec.zig");

const Ulid = model.Ulid;
const Task = model.Task;
const Event = model.Event;
const State = model.State;

/// Map key: the 26-byte ULID text (a fixed array auto-hashes cleanly, unlike a
/// wrapping struct in some Zig versions).
const Key = [ulid.len]u8;

fn key(u: Ulid) Key {
    return u.text;
}

/// Composite key for a (from, to) edge tombstone: concatenate both ULID texts.
pub fn edgeKey(from: Ulid, to: Ulid) [ulid.len * 2]u8 {
    var k: [ulid.len * 2]u8 = undefined;
    @memcpy(k[0..ulid.len], &from.text);
    @memcpy(k[ulid.len..], &to.text);
    return k;
}

/// `current` with `text` appended the way `appendBody` folds it: exactly one
/// blank line between the old body and the new text, whatever trailing
/// newlines the body has, and no separator when there is nothing to separate
/// from — so an accumulated diagnosis trail reads as distinct entries.
pub fn appendedBody(alloc: std.mem.Allocator, current: []const u8, text: []const u8) ![]const u8 {
    const head = std.mem.trimEnd(u8, current, "\n");
    if (head.len == 0) return alloc.dupe(u8, text);
    return std.mem.concat(alloc, u8, &.{ head, "\n\n", text });
}

/// One body-writing event recovered from history (`trk tombstones --rebuild`).
///
/// `ord` is the tie-break for equal `ts`: ascending = earlier in the log. The
/// history walk derives it from (commit age, line position), because within one
/// millisecond the file order is the only order there was.
pub const BodyEvent = struct { ts: i64, append: bool, text: []const u8, ord: u64 = 0 };

/// The body those events fold to, as the store's own fold would have left it:
/// replayed in ts order, a `setBody` replaces and an `appendBody` goes on top
/// via `appendedBody` — so the latest set is the base and later appends layer
/// over it, and an append older than that set is (correctly) gone. Equal ts
/// falls back to `ord`. Byte-identical duplicates (the same line seen on
/// several branches) are folded once. `events` is sorted in place.
pub fn foldBodyEvents(alloc: std.mem.Allocator, events: []BodyEvent) ![]const u8 {
    std.sort.pdq(BodyEvent, events, {}, struct {
        fn lt(_: void, a: BodyEvent, b: BodyEvent) bool {
            if (a.ts != b.ts) return a.ts < b.ts;
            return a.ord < b.ord;
        }
    }.lt);
    var body: []const u8 = "";
    for (events, 0..) |ev, i| {
        var dup = false;
        var j = i;
        while (j > 0 and events[j - 1].ts == ev.ts) {
            j -= 1;
            const o = events[j];
            if (o.append == ev.append and std.mem.eql(u8, o.text, ev.text)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        body = if (ev.append) try appendedBody(alloc, body, ev.text) else try alloc.dupe(u8, ev.text);
    }
    return body;
}

pub const tracker_subdir = ".tracker";
pub const log_name = "log.jsonl";
/// Room for `.{name}.tmp.{16 hex}` temp names (`atomicWrite`, `replaceLogLocked`).
const tmp_name_max = 96;
pub const snapshot_name = "snapshot.jsonl";
pub const config_name = "config.json";
/// Git merge semantics for the store's three files, written by `trk init` INTO
/// `.tracker/` rather than the repo root. Two reasons it lives here and not
/// there: git resolves attributes per directory and the file nearest the path
/// WINS, so these pins cannot be overridden by a later root-level glob (a root
/// `*.jsonl merge=union` would otherwise silently capture the two baselines);
/// and `.tracker/` is a directory trk owns, so writing it needs no append-to-a-
/// foreign-file semantics and cannot clobber a project's own attributes.
/// Patterns are relative to this file's own directory, so it works whether or
/// not `.tracker/` sits at the repo root (`discover.findRoot` does not assume
/// it does).
pub const gitattributes_name = ".gitattributes";
pub const gitattributes_text =
    \\# Written by `trk init`. Kept INSIDE .tracker/ deliberately: git resolves
    \\# attributes per directory and the file nearest the path wins, so these
    \\# cannot be overridden by a broader pattern in a parent .gitattributes.
    \\#
    \\# The append-only event log: every line is an independent, idempotent event.
    \\# Union-merge so parallel-worktree appends combine instead of conflicting —
    \\# that is what lets a lane close its OWN tasks in its worktree and have the
    \\# events merge on integration. Merge-SAFE, not a general CRDT: it rests on
    \\# the fan-out invariant that each writer mutates only its own disjoint tasks.
    \\log.jsonl merge=union
    \\#
    \\# Whole-file baselines, written ONLY by a serialized, orchestrator-only
    \\# `compact` (read-modify-rename, not append). Two sides diverging here means
    \\# two compactions raced — a rule violation that must SURFACE as a conflict,
    \\# never be silently combined. snapshot.jsonl is replayed on every load, so a
    \\# union merge would interleave two baselines and duplicate/revert state;
    \\# quarantine.jsonl (the ghost-retirement spool) is never read back by trk, so
    \\# unioning it is merely wrong rather than corrupting — pinned for the same
    \\# reason and to keep the pair symmetric.
    \\snapshot.jsonl merge=text
    \\quarantine.jsonl merge=text
    \\#
    \\# The tombstone index: one append-only line per task `compact` physically
    \\# GC'd, so a citation of a compacted id still RESOLVES (`trk show`) instead
    \\# of reading as never-existed. Per-line independent and append-only exactly
    \\# like log.jsonl, so union — two branches that each carry a compact combine
    \\# their tombstones instead of one erasing the other's. A duplicate line is
    \\# harmless: the reader keys by id, last line wins.
    \\tombstones.jsonl merge=union
    \\#
    \\# The tombstone BODIES: one line per compacted id carrying its final body,
    \\# kept apart from the index so no ordinary command ever parses it. Same
    \\# per-line, append-only, last-line-wins shape as the index, so union.
    \\tombstone-bodies.jsonl merge=union
    \\
;

/// The merge pin lines `gitattributes_text` must carry, one per store file.
/// `trk init` writes the template; `Cli` checks an existing store's file for
/// each of these. Declared once: the comptime block below fails the build if a
/// pin is not a whole line of the template.
pub const merge_pins = [_][]const u8{
    log_name ++ " merge=union",
    snapshot_name ++ " merge=text",
    quarantine_name ++ " merge=text",
    tombstones_name ++ " merge=union",
    tombstone_bodies_name ++ " merge=union",
};

comptime {
    @setEvalBranchQuota(100_000);
    for (merge_pins) |pin| {
        var found = false;
        var it = std.mem.splitScalar(u8, gitattributes_text, '\n');
        while (it.next()) |line| {
            if (std.mem.eql(u8, line, pin)) found = true;
        }
        if (!found) @compileError("merge pin is not a whole line of gitattributes_text: " ++ pin);
    }
}

/// Ignore rule for the store's own ephemeral output, written by `trk init`
/// INTO `.tracker/` for the same reason `gitattributes_text` is: git resolves
/// ignores per directory too, so a pattern here is immune to a repo's root
/// `.gitignore` never mentioning it, and needs no git-root discovery since it
/// is relative to this file's own directory. Only `backup/` (see
/// `backup_subdir`) and a crash-orphaned atomic-write temp file are listed —
/// `log.jsonl`, `snapshot.jsonl`, `config.json`, `.gitattributes`,
/// `quarantine.jsonl`, `tombstones.jsonl` and `tombstone-bodies.jsonl` are all
/// meant to be committed, so none of them belongs here.
pub const gitignore_name = ".gitignore";
pub const gitignore_text =
    \\# Written by `trk init`. Kept INSIDE .tracker/ deliberately: git resolves
    \\# ignores per directory, so this is immune to a root .gitignore never
    \\# mentioning it. log.jsonl, snapshot.jsonl, config.json, .gitattributes,
    \\# quarantine.jsonl, tombstones.jsonl and tombstone-bodies.jsonl are all
    \\# meant to be committed — nothing here ignores them.
    \\#
    \\# compact's pre-rewrite backups (Config.backup_retain bounds how many it
    \\# keeps, but even one full log+snapshot copy is a permanent untracked
    \\# stray if `git status` never learns to skip it).
    \\backup/
    \\#
    \\# A crash between atomicWrite's temp-file write and its rename leaves a
    \\# `.<name>.tmp.<hex>` file behind (see Store.atomicWrite) — rare, but the
    \\# same untracked-forever shape as the backup dir above.
    \\.*.tmp.*
    \\
;

/// Where `compact` parks the log lines of ghost ids before it truncates the
/// log (see `Store.compact`). Append-only and never read back by trk — it is a
/// recovery spool for a human, not part of the fold. Pinned to the default text
/// merge driver alongside `snapshot.jsonl` (see `gitattributes_text`): it is a
/// whole-file rewrite by a serialized `compact`, so two sides diverging on it
/// means two compactions raced, which must surface rather than be combined.
/// (Unioning it would NOT resurrect anything — nothing replays this file; that
/// hazard belongs to `log.jsonl`.)
pub const quarantine_name = "quarantine.jsonl";

/// The TOMBSTONE INDEX: one line per task `compact` physically GC'd out of the
/// store (01M2M2K1J).
///
/// THE GAP IT CLOSES. `compact` is the only thing that destroys an id:
/// `serializeState` skips every `isCollectable` task (dropped/archived/ghost)
/// and every edge touching one, then the log is truncated. After that the id is
/// in NO file under `.tracker/` — so `trk show <id>` answers "no task matches",
/// which is byte-identical to the answer for an id that never existed. Those
/// are opposite facts and the difference matters: a wrong "dangling" verdict
/// invites someone to "fix" a citation that was correct. Measured 2026-09-12 in
/// the Enix repo: `show` called 01M1RQ7XK and 01M0QJWJ7 dangling while
/// `scripts/dangling-tracker-id-lint.sh` scanned 29,792 citations and found
/// 11,207 live, 18,585 historical and 0 dangling.
///
/// WHERE THE LINT RECOVERED IT, AND WHY THAT IS NOT ENOUGH. The lint's
/// `build_hist_set` runs `git log --all -p -- .tracker/log.jsonl` and greps
/// every id-shaped string out of the whole diff — the pre-compact log lines
/// survive in git even though the working tree no longer has them. It is
/// correct and it is the proof the information is recoverable, but it is not a
/// mechanism an interactive verb can use: measured on the Enix repo (10,574
/// commits touch that path) it is ~31 s and ~162 MB of diff output for a single
/// yes/no question.
///
/// SO THE STORE KEEPS ITS OWN RECORD. `compact` appends one line here for each
/// task it collects, BEFORE anything destructive happens, and `load` folds the
/// file into `Store.tombstones`. A lookup is then a hash probe, and the answer
/// is a real record (title, why it left, arcs it belonged to, when) rather than
/// a bare "it existed". Unlike `quarantine_name` this file IS read back by trk.
///
/// Bounded by construction: one short line per task ever collected, never per
/// event, and it carries no bodies (those live in `tombstone_bodies_name`).
pub const tombstones_name = "tombstones.jsonl";

/// The tombstone BODIES (01M3YMBZP): one append-only `{"id":..,"body":..}` line
/// per compacted id holding its final body, last line wins. A sibling of the
/// index, never part of it: every command loads the index, and bodies would
/// multiply its size (~22 MB beside a 1.7 MB index on Enix). `load` NEVER reads
/// this file; only `lookupTombstoneBody` (`trk show` on a compacted id) and the
/// `tombstones` maintenance verbs do, by substring scan. No line numbers or
/// byte offsets are stored anywhere: union-merge interleaves lines and autocrlf
/// shifts bytes, so a stored position would need a scan fallback anyway.
pub const tombstone_bodies_name = "tombstone-bodies.jsonl";

/// Subdirectory (under `.tracker/`) holding `compact`'s pre-rewrite backups,
/// one run dir per compact (`backupDirName`), bounded by
/// `Config.backup_retain` (see `Store.compact`, `writeBackup`,
/// `evictOldBackups`).
pub const backup_subdir = "backup";

/// One `archive.routes` entry (see `Config.archive_routes`): a task carrying
/// `tag` routes its changelog bullet to `out` instead of `archive_out`.
/// Arena-owned strings.
pub const ArchiveRoute = struct { tag: []const u8, out: []const u8 };

/// Persisted per-repo config (`.tracker/config.json`). Purely optional: a repo
/// with no config file behaves exactly as before (every field null → callers
/// fall back to their prior default, which is stdout for render/archive). The
/// only job today is to persist the render/archive output path so `trk render`
/// need not be handed `--out docs/TODO.md` on every call. Fields are arena-owned.
pub const Config = struct {
    /// `render.out` — where `trk render` writes with no `--out`. null → stdout.
    render_out: ?[]const u8 = null,
    /// `render.brief` (a JSON boolean) — `trk render` emits the brief projection
    /// (titles plus a one-line summary, bodies behind `show`) unless `--full`.
    render_brief: bool = false,
    /// `archive.out` — where `trk archive` writes its draft with no `--out`,
    /// and where a task lands that matches none of `archive_routes` below.
    /// null → stdout.
    archive_out: ?[]const u8 = null,
    /// `archive.decisions_out` — where a graduating DECISION's record goes
    /// (01M2VPC6K). null → wherever ordinary work goes, so a repo that does not
    /// care loses nothing. Matched on the task's NATURE (`isDecision`), never on
    /// a tag, so nothing has to be tagged and nothing can be forgotten — which
    /// is what made a tag-keyed decisions route fragile. Exists because a
    /// repo's changelog can have a ruled content policy ("completed, verified
    /// code only") that a log of answered QUESTIONS does not belong in.
    /// Arena-owned.
    decisions_out: ?[]const u8 = null,
    /// `archive.routes` — per-task changelog destinations (01M2F8GBQ). A repo
    /// can own more than one changelog with a different content policy each —
    /// e.g. a top-level `docs/CHANGELOG.md` for work gated by the main test
    /// suite, next to a vendored sub-library's own changelog for work gated
    /// differently. `trk` has no opinion on what the split IS;
    /// it only guarantees that a task carrying a configured route's tag
    /// graduates to THAT file, in the SAME `archive` run as everything else,
    /// rather than silently landing in `archive_out` because that was the
    /// only destination the tool knew about. Empty when absent — the default
    /// that keeps a single-changelog repo's behavior byte-for-byte unchanged.
    /// See `Cli.resolveDestination`.
    archive_routes: []const ArchiveRoute = &.{},
    /// `add.arcless` — policy when `trk add` mints a task with neither `--in`
    /// nor `--arc`. `false` (default, `"warn"` or absent) prints a warning to
    /// stderr and proceeds; `true` (`"error"`) refuses the add outright. Warn
    /// is the default so a repo with no config behaves exactly as before.
    add_arcless_error: bool = false,
    /// `compact.backup_retain` — how many pre-compact backup runs
    /// `.tracker/backup/` keeps before evicting the oldest (see
    /// `Store.compact`, `evictOldBackups`). Defaults to
    /// `default_backup_retain`; a malformed or missing knob never disables
    /// the safety net it configures.
    backup_retain: usize = default_backup_retain,
    /// `views.<name>` — named `next` selections (01M5JAXKQT): `not_tags` drops
    /// any task carrying one of them, `tags` keeps only tasks carrying one of
    /// them. Sorted by name. A view with a malformed entry is NOT half-applied:
    /// it is left out and named in `views_ignored`, which the load warns about.
    views: []const View = &.{},
    /// Dotted config paths (`views`, `views.<name>`) skipped as malformed.
    views_ignored: []const []const u8 = &.{},
};

/// One `views.<name>` entry; strings arena-owned.
pub const View = struct {
    name: []const u8,
    tags: []const []const u8 = &.{},
    not_tags: []const []const u8 = &.{},
};

/// Default `compact.backup_retain` (see `Config.backup_retain`) for a repo
/// with no config file or no `compact` section.
pub const default_backup_retain: usize = 10;

/// The result of `editConfig`: the whole re-serialized config document and
/// whether the edit changed anything (an `unset` of an absent key does not).
pub const ConfigEdit = struct {
    text: []u8,
    changed: bool,
};

pub const ConfigEditError = error{
    /// The existing config is not a JSON object.
    ConfigMalformed,
    /// The dotted key is empty or has an empty segment.
    BadConfigKey,
    /// The value is not a JSON value.
    BadConfigValue,
    /// A segment of the key, short of its last, names a non-object value.
    ConfigKeyNotObject,
} || std.mem.Allocator.Error;

/// Set (`value` = JSON text) or remove (`value` = null) the key
/// (`dotted`, e.g. `archive.out`) in the config document `bytes` (null: no file yet,
/// read as `{}`), and return the whole document re-serialized with two-space
/// indentation, key order kept. Setting creates missing parent objects;
/// removing an absent key changes nothing. Pure: `trk config` does the I/O, so
/// the config is changed by a verb and never by hand. Caller frees `text`.
pub fn editConfig(gpa: std.mem.Allocator, bytes: ?[]const u8, dotted: []const u8, value: ?[]const u8) ConfigEditError!ConfigEdit {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var segs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dotted, '.');
    while (it.next()) |s| {
        if (s.len == 0) return error.BadConfigKey;
        try segs.append(arena, s);
    }

    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes orelse "{}", .{}) catch return error.ConfigMalformed;
    if (root != .object) return error.ConfigMalformed;
    const new_value: ?std.json.Value = if (value) |v|
        std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}) catch return error.BadConfigValue
    else
        null;

    var changed = false;
    var obj: *std.json.ObjectMap = &root.object;
    walk: for (segs.items, 0..) |seg, i| {
        if (i == segs.items.len - 1) {
            if (new_value) |nv| {
                try obj.put(arena, seg, nv);
                changed = true;
            } else {
                changed = obj.orderedRemove(seg);
            }
            break :walk;
        }
        if (obj.getPtr(seg)) |child| {
            if (child.* != .object) {
                if (new_value == null) break :walk; // nothing at this path to remove
                return error.ConfigKeyNotObject;
            }
            obj = &child.object;
        } else {
            if (new_value == null) break :walk;
            try obj.put(arena, seg, .{ .object = .empty });
            obj = &obj.getPtr(seg).?.object;
        }
    }

    const body = try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 });
    const text = try gpa.alloc(u8, body.len + 1);
    @memcpy(text[0..body.len], body);
    text[body.len] = '\n';
    return .{ .text = text, .changed = changed };
}

/// The prose shapes that carried a DECISION before decisions were a node
/// (01M2VFX25). Matched case-insensitively as substrings of a body line.
///
/// NOT a guard vocabulary any more. `archive` no longer scans bodies at all:
/// a fork is its own node, so archiving the task that raised it cannot bury
/// it, and there is nothing left for a scan to protect. This list survives for
/// exactly one caller — `trk migrate-decisions`, which scans ONCE, reports what
/// it finds, and files nothing. That is a one-shot, opt-in, human-reviewed
/// FINDER for prose written before the mechanism existed, which is what makes
/// archaeology acceptable there and not on every archive run.
///
/// It deliberately carries NO project's tag name (it used to lead with one).
/// `migrate-decisions` takes the legacy tag as `--from-tag` and scans for that
/// too, so the vocabulary a repo used is the repo's to supply and trk ships
/// none of it.
pub const legacy_decision_markers: []const []const u8 = &.{
    "OPEN QUESTION",
    "FIX NOTE",
    "your call",
    "TODO",
};

pub const Error = error{
    DependencyCycle,
    /// `T in X` named an `X` that is not a declared arc (`trk arc X` / `trk
    /// add --arc`, or the deprecated `arc:` tag) — see `isArc`'s doc comment
    /// for why this can no longer be inferred from the edge itself. Not
    /// raised for a literal self-membership (`T in T`): that shape is left to
    /// the existing self-loop/cycle rejection regardless of declaration, so a
    /// direct `Store.append` caller doing `x in x` still gets the
    /// pre-existing `DependencyCycle` diagnosis, not this one.
    UndeclaredArc,
    /// `setState claimed` on a task that is not `open` — see
    /// `State.claimRefusal` for the reasons, which the CLI turns into a hint.
    ClaimRequiresOpen,
    /// `setState claimed` on a member of an arc another holder holds, by a
    /// claimer holding no arc the task is in (design.md "Held arcs"). A write-time
    /// judgment only; the fold applies such a claim.
    ArcHeld,
    /// `setState claimed` without a holder. A lease nobody can be asked about
    /// or release by name is the stranding this exists to prevent.
    HolderRequired,
    /// `setState claimed`/`submitted` on a declared DECISION. A decision is a
    /// question, not work: leasing one starts `stale`/`release` bookkeeping on
    /// something nobody is building.
    DecisionNotWork,
    /// A task may not be both an arc root and a decision. An arc contains work;
    /// a decision is a question — and `rule` closes its target, so a task that
    /// were both would have its arc closed with members still open.
    DecisionNotArc,
    /// A write found, under the log's exclusive lock, that `log.jsonl` is no
    /// longer an append-only extension of what this Store loaded (rewritten,
    /// or an appended line a fresh load would order differently, or a
    /// resurrected duplicate). Nothing was written; rerun against a fresh
    /// load (01M8NWABF).
    LogChanged,
    /// A write needs an exclusive file lock and this filesystem cannot give one
    /// (a `\\wsl$` 9P share, a lockless NFS). Nothing was written: trk never
    /// writes unlocked. Reads still work, unlocked (`readIdent`).
    LocksUnsupported,
    /// Windows only: `NtLockFile` answered INSUFFICIENT_RESOURCES. Transient
    /// and hard: the operation fails and says so. (POSIX ENOLCK is classified
    /// "filesystem cannot lock" instead; see `lockUnsupported`.)
    LockResourcesExhausted,
} || std.mem.Allocator.Error;

/// Bytes of the loaded log kept at each end for the cheap rewrite check.
const log_window = 4096;

/// A file's identity as the catch-up compares it: the same inode (file index
/// on Windows), size and mtime means the same bytes unless something rewrote
/// it in place.
/// The two raw files `load` folds, each null when absent.
pub const SnapshotAndLog = struct { snap: ?[]u8 = null, log: ?[]u8 = null };

const FileIdent = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: i96,

    fn of(st: Io.File.Stat) FileIdent {
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds };
    }

    fn eql(a: ?FileIdent, b: ?FileIdent) bool {
        if (a == null or b == null) return a == null and b == null;
        return a.?.inode == b.?.inode and a.?.size == b.?.size and a.?.mtime == b.?.mtime;
    }
};

/// A `needs` edge in memory.
pub const Needs = model.Needs;
/// An `in` membership edge in memory.
pub const In = model.In;
pub const Raises = model.Raises;

/// Endpoints of the back-edge that closes a self-wait cycle (see
/// `findSelfWaitCycles`). Just a (from, to) pair — reuses `Needs`'s shape
/// since a report is two ids, regardless of whether the closing edge was a
/// genuine `needs` edge or an `in` membership edge (always reported in its
/// needs-EQUIVALENT direction: arc -> task, i.e. "arc depends on task").
pub const SelfWaitPair = Needs;

/// One log line `Store.load` could not interpret because its `op` is not in
/// this binary's `model.Op` (see `Store.skipped_unknown_ops`).
pub const SkippedOp = struct {
    /// The raw, unrecognized `op` string. gpa-owned; freed in `deinit`.
    op: []const u8,
};

/// A persisted `short` the fold refused (see `Store.bad_shorts`).
pub const BadShort = struct {
    id: Ulid,
    short: []const u8,
};

/// One task whose late-merged log events were withheld as provably stale (see
/// `Store.superseded` / `Store.supersededBy`).
pub const Superseded = struct {
    id: Ulid,
    /// How many of that task's events were withheld.
    events: usize,
};

/// One record in the tombstone index (`tombstones_name`): a task that WAS real
/// and that `compact` physically GC'd out of the store. Enough to answer "this
/// id existed, here is what it was, here is why it is gone" — deliberately NOT
/// the whole task: no body, because the index must stay small enough to load on
/// every command, and the body is still recoverable from git history and from
/// `.tracker/backup/`.
pub const Tombstone = struct {
    /// Why a task left the live store, decoded once from its wire token
    /// (`token`): a `State` name, `ghost`, `unknown` (a record recovered from
    /// history with no `setState`), or `other`, a token this build does not know
    /// (written by a newer trk): kept verbatim so a re-emit never rewrites it,
    /// and never true for any `is` check.
    pub const Reason = union(enum) {
        state: State,
        ghost,
        unknown,
        other: []const u8,

        pub fn token(r: Reason) []const u8 {
            return switch (r) {
                .state => |st| st.toString(),
                .ghost => "ghost",
                .unknown => "unknown",
                .other => |o| o,
            };
        }

        /// `s` is borrowed; an unknown token is dup'd with `arena`.
        pub fn parse(arena: std.mem.Allocator, s: []const u8) !Reason {
            if (std.mem.eql(u8, s, "unknown")) return .unknown;
            if (std.mem.eql(u8, s, "ghost")) return .ghost;
            if (State.fromString(s)) |st| return .{ .state = st };
            return .{ .other = try arena.dupe(u8, s) };
        }

        pub fn is(r: Reason, st: State) bool {
            return switch (r) {
                .state => |x| x == st,
                else => false,
            };
        }
    };

    /// Who wrote the record: `compact` at the moment of collection, or
    /// `git-history`, recovered after the fact by `trk tombstones --rebuild`.
    /// A token this build does not know is `other`, kept verbatim and equal to
    /// no kind (`is`).
    pub const Src = union(enum) {
        compact,
        @"git-history",
        other: []const u8,

        pub fn token(r: Src) []const u8 {
            return switch (r) {
                .other => |o| o,
                else => @tagName(r),
            };
        }

        /// `s` is borrowed; an unknown token is dup'd with `arena`.
        pub fn parse(arena: std.mem.Allocator, s: []const u8) !Src {
            if (std.mem.eql(u8, s, "compact")) return .compact;
            if (std.mem.eql(u8, s, "git-history")) return .@"git-history";
            return .{ .other = try arena.dupe(u8, s) };
        }

        pub fn is(r: Src, comptime kind: enum { compact, @"git-history" }) bool {
            return switch (r) {
                .other => false,
                inline else => |_, tag| comptime std.mem.eql(u8, @tagName(tag), @tagName(kind)),
            };
        }
    };

    /// Was the task a declared decision? `unknown` is a line written before the
    /// field existed (not "no"); a `compact` or `--rebuild` record always
    /// records `yes`/`no`, and `--rebuild` upgrades an `unknown`.
    pub const Decision = enum {
        unknown,
        yes,
        no,

        pub fn of(b: bool) Decision {
            return if (b) .yes else .no;
        }
    };

    id: Ulid,
    /// The frozen short id it displayed as, when it had one. Citations in the
    /// corpus are overwhelmingly SHORT ids, so a tombstone that could only be
    /// found by its full 26-char id would miss the case this exists for.
    short: ?[]const u8 = null,
    title: []const u8 = "",
    /// Why it left the live store: `"archived"`, `"dropped"`, `"ghost"`, or
    /// `"unknown"` for a record recovered from history that carried no
    /// `setState` (see `Cli.cmdTombstones`'s rebuild).
    reason: Reason = .unknown,
    /// The arcs it was a member of when it was collected.
    arcs: []const Ulid = &.{},
    /// The DECISIONS this task had raised when it was collected (01M2VFW5F).
    ///
    /// On the TASK side, not the decision side, and that direction is the whole
    /// point: the case that loses information is a raiser archived+compacted
    /// while the decision it raised is still LIVE. `serializeState` drops every
    /// edge with a collected endpoint (a surviving edge to a collected id would
    /// re-materialize it as a ghost on the next load), so without this the live
    /// decision silently loses its provenance. `show <decision>` then finds its
    /// raisers by the same reverse lookup `compactedMembers` does for arcs.
    /// A record on the decision's own side would only help once the decision
    /// itself was collected — by which time it is ruled and the provenance is
    /// archaeology.
    raised: []const Ulid = &.{},
    /// Was it a declared decision (NATURE, kept past ruling)? With `ruled_by`
    /// and `cites` below it lets a consumer prove a compacted decision was
    /// ruled, by whom, without the live record (01M8NRG4R). All three are absent
    /// on a line written before they existed, and decode as unknown/null/empty.
    decision: Decision = .unknown,
    /// `ruled_by`/`cites` below came from a `tombstone-amend` line, not from
    /// this record's own line. The writers decide on the record's OWN fields
    /// only, so an amend never blocks `--rebuild` from recovering the real
    /// ruling (01M8NV484).
    ruled_by_amended: bool = false,
    /// WHO ruled, from the live task's newest `setRuling`; null = unknown.
    ruled_by: ?[]const u8 = null,
    /// What that ruling cited, verbatim.
    cites: []const []const u8 = &.{},
    /// When `compact` collected it (ms epoch); `0` = unknown (recovered).
    ts: i64 = 0,
    /// `"compact"` — written at the moment of collection — or `"git-history"`,
    /// recovered after the fact by `trk tombstones --rebuild` for an id that was
    /// compacted away before this index existed.
    src: Src = .compact,

    pub fn isDecision(t: Tombstone) bool {
        return t.decision == .yes;
    }

    /// Was this a declared decision that ended RULED (`done`/`archived`)? What a
    /// `--cites` on a compacted id and the provenance walk accept (01M5V39A5).
    /// A `dropped`, `ghost` or `unknown` end is never a ruling.
    pub fn isRuledDecision(t: Tombstone) bool {
        return t.isDecision() and (t.reason.is(.archived) or t.reason.is(.done));
    }
};

/// One `tombstone-amend` record (01M8NV484): the ruling provenance a compacted
/// decision never had, written later by `trk rule --stamp`. Folded onto its
/// `Tombstone` by `Store.loadTombstones`; never a record of its own.
pub const AmendConflict = struct { id: Ulid, kept: []const u8, dropped: []const u8 };

pub const TombstoneAmend = struct {
    id: Ulid,
    ruled_by: []const u8,
    cites: []const []const u8 = &.{},
    ts: i64 = 0,

    /// Total order over amends, independent of file order: the union-merged
    /// file may interleave two branches' lines either way round, and the fold
    /// must land on the same record regardless.
    fn lessThan(_: void, a: TombstoneAmend, b: TombstoneAmend) bool {
        if (a.ts != b.ts) return a.ts < b.ts;
        const idc = std.mem.order(u8, &a.id.text, &b.id.text);
        if (idc != .eq) return idc == .lt;
        const bc = std.mem.order(u8, a.ruled_by, b.ruled_by);
        if (bc != .eq) return bc == .lt;
        const n = @min(a.cites.len, b.cites.len);
        for (0..n) |i| {
            const cc = std.mem.order(u8, a.cites[i], b.cites[i]);
            if (cc != .eq) return cc == .lt;
        }
        return a.cites.len < b.cites.len;
    }
};

/// One body append that a later WHOLE-body write discarded (01M32AHNQ). See
/// `Store.findLostAppends`.
pub const LostAppend = struct {
    id: Ulid,
    /// `ts` of the body write whose text was lost.
    lost_ts: i64,
    /// `ts` of the whole-body `setBody` that discarded it.
    clobber_ts: i64,
    /// The discarded text, separator trimmed. Owned by the caller's allocator.
    text: []const u8,
};

/// What `Store.lookupTombstone` found for one citation.
pub const TombstoneMatch = union(enum) {
    /// No tombstone matches — genuinely nothing the store has ever heard of.
    none,
    one: *const Tombstone,
    /// The prefix matches this many tombstones; the caller must say so rather
    /// than pick one (same contract as `Cli.resolve`'s `AmbiguousId`).
    ambiguous: usize,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    /// Arena owning all task strings/tags/docrefs/edges — freed wholesale on deinit.
    arena: std.heap.ArenaAllocator,
    io: Io,
    dir: Io.Dir,

    tasks: std.AutoHashMapUnmanaged(Key, Task) = .empty,
    needs: std.ArrayList(Needs) = .empty,
    ins: std.ArrayList(In) = .empty,
    /// Hashed membership mirrors of the three edge lists, kept in step by the
    /// fold (`apply` is the only writer). They replace per-event linear scans,
    /// which made load O(E^2) on dep-heavy stores. The lists stay the source of
    /// order; these only answer "is this pair already present". `ins_index`
    /// also gives the position, so a repeat `in` can update `seq` in place.
    needs_set: std.AutoHashMapUnmanaged([ulid.len * 2]u8, void) = .empty,
    ins_index: std.AutoHashMapUnmanaged([ulid.len * 2]u8, usize) = .empty,
    raises_set: std.AutoHashMapUnmanaged([ulid.len * 2]u8, void) = .empty,
    /// True only inside `foldBytes`: removals (`undep`/`unin`/`unraises`) then
    /// just drop the pair from its set/index in O(1) and leave the list slot
    /// dead; `compactDeadEdges` sweeps the dead slots out in one pass when the
    /// fold ends. Safe because a removal also records a tombstone, so a dead
    /// pair can never be re-added, and nothing reads the lists mid-fold.
    defer_edge_removal: bool = false,
    /// Linear scan steps taken by the edge fold (list scans on removal, `ins`
    /// re-pointing). A deterministic guard for the O(1) claim: a log of adds
    /// and deps must leave it at 0. See the "scan steps" test.
    edge_scan_steps: usize = 0,
    /// Dead list slots left by deferred removals this fold; `compactDeadEdges`
    /// only sweeps when it is nonzero.
    dead_edge_slots: usize = 0,
    /// Index into `superseded` by task id, so `noteSuperseded` is O(1).
    superseded_idx: std.AutoHashMapUnmanaged(Key, usize) = .empty,
    /// Tombstone set for `undep` ops: every (from,to) pair for which an `undep`
    /// has been applied. A `dep` for the same pair is a no-op if this set
    /// contains it, so a tombstone beats a `dep` regardless of fold order (the
    /// union-merge determinism requirement).
    dep_tombstones: std.AutoHashMapUnmanaged([ulid.len * 2]u8, void) = .empty,
    /// Tombstone set for `unin` ops: every (task,arc) pair for which a `unin`
    /// has been applied. Exact mirror of `dep_tombstones` for the `in` edge
    /// kind — an `in` for the same pair is a no-op if this set contains it, so
    /// the tombstone beats an `in` regardless of fold order.
    in_tombstones: std.AutoHashMapUnmanaged([ulid.len * 2]u8, void) = .empty,
    /// Doc-id registry: maps stable doc_id strings to repo-relative paths.
    /// Keys and values are arena-owned. Last-write-wins: a second setDocPath for
    /// the same doc_id replaces the path in the map (old key/value stay in the
    /// arena — cheap and correct since the arena only grows until deinit).
    doc_paths: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Explicitly declared arc roots (`trk arc <id>` / `trk add --arc`), folded
    /// from `arcDeclare` events. A member of this set is an arc even with zero
    /// `in` members — the structural fix for an empty goal that was previously
    /// inexpressible. See `isArc`.
    declared_arcs: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// Explicitly declared DECISIONS (`trk decision`), folded from
    /// `decisionDeclare` events. Declaration is NATURE, not lifecycle: a
    /// decision stays in this set once it is ruled, exactly as an arc stays an
    /// arc once it is done. `trk rule` resolves one by setting `done` and must
    /// never remove it from here — otherwise the answered question becomes an
    /// ordinary open task and `next` hands it out as work. See `isDecision`.
    declared_decisions: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// `raises` edges: which task raised which decision. PROVENANCE ONLY — no
    /// dependency, no scheduling effect, and deliberately NOT walked by
    /// `combinedReaches`/`checkAcyclic`, because it encodes no waiting and
    /// walking it would reject the ordinary shape where a task both raised a
    /// decision and needs it. Whether a decision blocks a task is a separate,
    /// ordinary `needs` edge.
    raises_edges: std.ArrayList(Raises) = .empty,
    /// Tombstone set for `unraises` ops: every (task,decision) pair for which an
    /// `unraises` has been applied. Exact mirror of `dep_tombstones` /
    /// `in_tombstones` — an edge is authorable from either endpoint and so can
    /// genuinely be raced, which is why it needs a tombstone map rather than
    /// `untag`'s plain list removal.
    raises_tombstones: std.AutoHashMapUnmanaged([ulid.len * 2]u8, void) = .empty,
    /// Standing-arc markers (`trk arc <id> --standing`), folded from
    /// `arcStanding{standing:true}` events. A member is excluded from `next`'s
    /// ready frontier UNCONDITIONALLY, drained or not — see `isStanding` and
    /// `next`.
    standing_arcs: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// Parsed `.tracker/config.json` (defaults when the file is absent). Loaded
    /// by `load` alongside the event fold; best-effort (a malformed file yields
    /// defaults and sets `config_malformed` rather than failing the command).
    config: Config = .{},
    /// True iff a `config.json` was present but could not be parsed as the
    /// expected JSON object. main.zig surfaces a one-line stderr warning; the
    /// command still runs with default config.
    config_malformed: bool = false,
    /// True iff `config.json` exists but could not be read (not "absent", not
    /// "malformed"): a permission or I/O error. Warned like `config_malformed`.
    config_unreadable: bool = false,
    /// Same for `tombstones.jsonl`: present but unreadable, so every compacted
    /// citation resolves as unknown until it is fixed.
    tombstones_unreadable: bool = false,
    /// True iff `config.json` still has `archive.require_gate`, a key removed
    /// with `archive --gate` (01M5C71HG). Ignored; the load warns and names the
    /// `trk config unset` that clears it.
    config_stale_require_gate: bool = false,
    /// EVERY self-wait cycle found in the loaded log — mediated by `in` (arc
    /// membership), NOT a plain `needs` cycle (those still hard-fail `load`
    /// via `checkAcyclic`). Empty = none found. Set by `load` from
    /// `findSelfWaitCycles`; main.zig surfaces each pair as a one-line
    /// stderr warning, same shape as `config_malformed` — the log still
    /// loads, because refusing would brick a repo the bug already reached
    /// (exactly the state a real repo was found in — see
    /// `findSelfWaitCycles`'s doc). Plural, not `?SelfWaitPair`, because a
    /// log can carry more than one independent stuck pair (e.g. two
    /// unrelated bad merges) — reporting only the first would leave every
    /// OTHER cycled task exactly as silently unreachable as the bug this
    /// mechanism exists to kill. gpa-owned; freed in `deinit`.
    self_wait_cycles: std.ArrayList(SelfWaitPair) = .empty,
    /// EVERY log line `load` skipped because its `op` is not recognized by
    /// this binary (01KYT2QET, 2026-07-30). Empty = none found. `load`
    /// no longer hard-fails on an unrecognized op — a single line carrying a
    /// new op used to brick every not-yet-updated binary's READS, not just
    /// its writes (measured: `trk unin` was unusable on any checkout that
    /// hadn't picked up the new op, for hours, on a single-user machine).
    /// Skipping is the default because it is SAFE for every op that exists
    /// today (see `json_codec.zig`'s file-doc comment) — an old binary that
    /// misses an edge-ADD under-connects (a task looks more blocked than
    /// truth) and one that misses an edge-REMOVE (`undep`/`unin`)
    /// over-connects (same direction: more blocked, never less) — neither
    /// direction can make the old binary see something as falsely ready,
    /// satisfied, or done. A future op whose skip WOULD move that direction
    /// (e.g. it revokes a satisfaction, or deletes a task rather than an
    /// edge) must opt out via `"breaking":true` in its own encode() case
    /// (`json_codec.peekUnknownOp`), which routes `load` to a hard failure
    /// instead of a silent skip for THAT op specifically. Same reporting
    /// shape as `self_wait_cycles`: plural (a log can carry more than one
    /// unrecognized op), collected by `load`, surfaced by
    /// main.zig as one warning per line, never fatal on its own. The
    /// ArrayList itself is gpa-owned (freed in `deinit`); each `.op` string
    /// is arena-owned (freed wholesale with the rest of the arena).
    skipped_unknown_ops: std.ArrayList(SkippedOp) = .empty,
    /// Every persisted `short` the fold refused (empty, longer than a ULID, or
    /// not a case-insensitive prefix of its id) — dropped so display falls
    /// back to the computed short. Reported by `appendLoadWarnings`. `short`
    /// is arena-owned.
    bad_shorts: std.ArrayList(BadShort) = .empty,
    /// Test seam: when set, the next log write puts down only this many bytes
    /// and then fails, to exercise the write-error rollback.
    fault_after_bytes: if (builtin.is_test) ?usize else void = if (builtin.is_test) null else {},
    /// How many `writeTail` calls this Store made. A batch is exactly one;
    /// pinned by tests, since a fault on the first write cannot tell a real
    /// batch from event-by-event writing.
    tail_writes: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    /// EVERY task id the fold materialized WITHOUT ever seeing an `add` for it
    /// — a ghost (01M0EJGYH, 2026-08-20). Sorted by id (the task map's
    /// iteration order is not deterministic, and a warning that reorders
    /// between runs is unreadable). Empty = none.
    ///
    /// `ensureNode` tolerates an event that arrives before its `add`, which a
    /// union-merged log legitimately produces; the tolerance is only wrong
    /// once the WHOLE fold is done and no add ever showed up. Measured in the
    /// Enix tracker: two June-era tasks surfaced with empty titles, no tags and
    /// no arcs but a full body, because `compact` GC'd their adds and a stale
    /// worktree then union-merged a lone `setBody` back in — replay rebuilt
    /// each task from that one event and reported nothing. Recovering the
    /// titles took digging the original `add` lines out of git history.
    ///
    /// Same reporting shape as `self_wait_cycles`: collected by `load`,
    /// surfaced by main.zig as one stderr warning per id, never fatal on its
    /// own — the data that IS there stays readable. `compact` GCs them,
    /// spooling their log lines to `quarantine.jsonl` first. gpa-owned; freed
    /// in `deinit`.
    ghost_tasks: std.ArrayList(Ulid) = .empty,
    /// EVERY log event `load` withheld because it predates its task's snapshot
    /// watermark — one entry per affected TASK (not per event; a resurrection
    /// re-merges whole regions, and a warning per line would be a wall of text
    /// nobody reads), carrying how many of its events were withheld. Empty =
    /// none. Never a silent drop: main.zig warns per entry, and the events are
    /// still in the log for a deliberate re-apply. See `supersededBy`.
    superseded: std.ArrayList(Superseded) = .empty,
    /// The newest `ts` folded so far, across every event. `compact` uses the
    /// per-task `Task.last_ts` rather than this, but a global figure is what
    /// makes "was anything at all timestamped" answerable.
    max_event_ts: i64 = 0,
    /// What this Store knows of the files it folded, for the under-lock
    /// catch-up (01M8NWABF). `log_len` is the byte length of `log.jsonl` it has
    /// folded (read at load, advanced by its own writes and each caught-up
    /// tail); `log_ident`/`snap_ident` are the identity (inode or file index,
    /// size, mtime) of the log and the snapshot as of that fold, null = absent.
    /// The identity decides whether the log is still the SAME file that only
    /// grew; the head/junction windows (`log_window` bytes of each end of the
    /// loaded prefix) catch an in-place rewrite that also grew it.
    log_len: u64 = 0,
    log_ident: ?FileIdent = null,
    snap_ident: ?FileIdent = null,
    log_head: [log_window]u8 = undefined,
    log_head_len: usize = 0,
    log_tail: [log_window]u8 = undefined,
    log_tail_len: usize = 0,
    /// A hash of EVERY folded log line, so a tail line byte-identical to one
    /// already folded (a union-merge resurrection) is dropped, as a fresh load
    /// (which keeps the first copy) would. 64-bit: only ever consulted on the
    /// catch-up path, where a collision costs one dropped line, never a
    /// load-time one.
    line_hashes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Newest folded ts per key that is NOT a task: an `in` (task, arc) pair and
    /// a `setDocPath` doc id (hashed; a collision only makes a refusal or a
    /// floor too strict). Task keys use `Task.last_ts`. dep/undep/unin/raises/
    /// unraises commute and have no key. See `keyFloor`.
    key_ts: std.AutoHashMapUnmanaged(u64, i64) = .empty,
    /// `load` ran (one-shot, see `load`).
    loaded: bool = false,
    /// Test hook: make every lock attempt report "unsupported", as a lockless
    /// filesystem would (CI has none).
    force_lock_unsupported: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    /// True once a read of `log.jsonl` went unlocked because the filesystem has
    /// no file locks; `appendLoadWarnings` says so once.
    reads_unlocked: bool = false,
    /// The open write session (`beginWrite`), holding the log's exclusive lock.
    session: ?LogLock = null,
    session_depth: usize = 0,
    /// Disk reads the under-lock catch-up did (windows and tail); stays 0
    /// for an uncontended write. Pinned by a test.
    catchup_reads: usize = 0,
    /// How many byte-identical duplicate lines the last `load` collapsed in the
    /// log. Purely informational (`apply` is idempotent, so a duplicate line was
    /// always a no-op) — it measures the event-bloat a union-merge resurrection
    /// leaves behind. See `load`.
    deduped_log_lines: usize = 0,
    /// Ids whose round-trip fingerprint diverged across `compact`'s own
    /// rewrite (01M0YESW6 — the last open silent-data-loss class: `compact`
    /// had no post-write self-check against the pre-state). Populated only
    /// when `compact` catches a mismatch, restores the pre-compact
    /// snapshot/log files, and returns `error.CompactVerifyFailed`; empty on
    /// every successful compact. Cleared at the start of every `compact`
    /// call. See `compact`, `fingerprintLiveTasks`. gpa-owned; freed in
    /// `deinit`.
    diverged_on_verify: std.ArrayList(Ulid) = .empty,
    /// The tombstone index, folded from `tombstones_name` by `load` — every
    /// task `compact` physically GC'd (01M2M2K1J). Sorted by id after load so
    /// listings are stable. The ArrayList is gpa-owned (freed in `deinit`);
    /// every string inside it is arena-owned. See `tombstones_name`.
    tombstones: std.ArrayList(Tombstone) = .empty,
    /// id -> index into `tombstones`. Gives O(1) exact lookup, and is how the
    /// fold does last-line-wins (a union-merged index can carry the same id
    /// twice) and how `compact` avoids re-recording an id already entombed.
    tombstone_index: std.AutoHashMapUnmanaged(Key, usize) = .empty,
    /// True while this Store already holds `tombstone_lock_name` (`compact`
    /// takes it for its whole run), so the writers it calls do not try to take
    /// it again — an `flock` is per open file description and would deadlock.
    tomb_lock_held: bool = false,
    /// Amend lines that lost to an earlier amend with a DIFFERENT ruler
    /// (01M8NV484): surfaced as a load warning, never silently dropped. Reset
    /// by `loadTombstones`; arena-owned strings.
    amend_conflicts: std.ArrayList(AmendConflict) = .empty,
    /// How many times this Store opened `tombstone_bodies_name`. `load` must
    /// leave it at 0 (01M3YMBZP: the bodies file is off the load path); a test
    /// asserts that, since a read cannot otherwise be told from not reading.
    bodies_file_reads: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    /// Count of `effectiveRanks` folds (a test pins a multi-id `show` to one).
    rank_folds: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    /// Read-side adjacency over `needs`/`ins` (see `GraphIndex`), built lazily
    /// by the first query that wants it and DROPPED by every mutation of either
    /// edge list (`dropGraphIndex`). Never stored across a write: the lists are
    /// the source of truth, this is a derived view.
    graph_idx: ?*GraphIndex = null,
    /// Index into the events of the last refused `appendBatch` whose own
    /// judgment refused it (null when it succeeded, or failed after judging,
    /// at the write). Lets a caller name WHICH edge closed a cycle.
    refused_index: ?usize = null,
    /// Diagnostic counters pinned by a test: how many times the index was built
    /// and how many whole-arc closures were computed. A per-command path must
    /// keep `arc_closures` at most one per arc, never one per output row.
    graph_builds: usize = 0,
    arc_closures: usize = 0,
    /// TEST-ONLY sabotage seam for `compact`'s round-trip self-verify (see
    /// store_test.zig): when set, `serializeState` writes THIS replacement
    /// body into the named id's persisted `add` event while leaving the
    /// in-memory task (and therefore the PRE-compact fingerprint) untouched —
    /// simulating "the write path silently corrupts a live task's content" so
    /// a test can prove the verify catches it. Gated on `builtin.is_test`
    /// (comptime-false in a real build), so the branch that reads it is never
    /// even compiled into a production binary — this field existing costs a
    /// few inert bytes there, nothing else.
    test_sabotage_body: if (builtin.is_test) ?struct { id: Ulid, replacement: []const u8 } else void =
        if (builtin.is_test) null else {},
    /// TEST-ONLY: called inside `compact`, after the original tombstone bytes
    /// are read and before anything is written, i.e. inside the window the
    /// compact-level tombstone lock exists to protect (comptime-gone in a
    /// real build, like `test_sabotage_body`).
    test_in_compact_window: if (builtin.is_test) ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } else void =
        if (builtin.is_test) null else {},
    /// TEST-ONLY: called by `load` once the snapshot is read and before the
    /// log is: the window in which a `compact` must not be able to slip both
    /// renames in.
    test_after_snapshot_read: if (builtin.is_test) ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } else void =
        if (builtin.is_test) null else {},
    /// TEST-ONLY: when set, `stampTs` reads this instead of the wall clock, so a test
    /// orders events by advancing it rather than sleeping past a millisecond tick.
    test_clock_ms: if (builtin.is_test) ?i64 else void = if (builtin.is_test) null else {},
    /// TEST-ONLY: called by `lockExclusive` once the file is open and just before
    /// the (blocking) lock call, so a test can wait for "this thread is about to
    /// queue on the lock" instead of sleeping.
    test_before_lock: if (builtin.is_test) ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } else void =
        if (builtin.is_test) null else {},
    /// TEST-ONLY: called inside `compact` right after the new log is renamed
    /// into place, before the verify reload: the window in which the new log
    /// must already be locked.
    test_in_verify_window: if (builtin.is_test) ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } else void =
        if (builtin.is_test) null else {},

    /// TEST-ONLY: fail the write of `name` (`atomicWrite`, or `replaceLogLocked`
    /// for the log, or `setLoadedLog` under that name) with `error.InjectedFault` after `skip` earlier writes of
    /// that name succeed, then disarm. A fault seam for the restore paths.
    test_fault: if (builtin.is_test) ?struct { name: []const u8, skip: usize } else void =
        if (builtin.is_test) null else {},

    fn testFault(self: *Store, name: []const u8) !void {
        if (self.test_fault) |*f| {
            if (!std.mem.eql(u8, f.name, name)) return;
            if (f.skip == 0) {
                self.test_fault = null;
                return error.InjectedFault;
            }
            f.skip -= 1;
        }
    }

    /// Open a store rooted at `dir`. Does NOT load — call `load` for that, or
    /// `openAndLoad`. `dir` is borrowed; the caller keeps ownership/closes it.
    pub fn open(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) Store {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .dir = dir,
        };
    }

    pub fn deinit(self: *Store) void {
        self.dropGraphIndex();
        self.tasks.deinit(self.gpa);
        self.needs.deinit(self.gpa);
        self.ins.deinit(self.gpa);
        self.needs_set.deinit(self.gpa);
        self.ins_index.deinit(self.gpa);
        self.raises_set.deinit(self.gpa);
        self.superseded_idx.deinit(self.gpa);
        self.dep_tombstones.deinit(self.gpa);
        self.in_tombstones.deinit(self.gpa);
        self.doc_paths.deinit(self.gpa);
        self.declared_arcs.deinit(self.gpa);
        self.standing_arcs.deinit(self.gpa);
        self.declared_decisions.deinit(self.gpa);
        self.raises_edges.deinit(self.gpa);
        self.raises_tombstones.deinit(self.gpa);
        self.self_wait_cycles.deinit(self.gpa);
        self.ghost_tasks.deinit(self.gpa);
        self.superseded.deinit(self.gpa);
        self.skipped_unknown_ops.deinit(self.gpa);
        self.bad_shorts.deinit(self.gpa);
        self.line_hashes.deinit(self.gpa);
        self.key_ts.deinit(self.gpa);
        if (self.session) |*lk| lk.close(self.io);
        self.diverged_on_verify.deinit(self.gpa);
        self.tombstones.deinit(self.gpa);
        self.amend_conflicts.deinit(self.gpa);
        self.tombstone_index.deinit(self.gpa);
        self.arena.deinit();
    }

    fn a(self: *Store) std.mem.Allocator {
        return self.arena.allocator();
    }

    // ----------------------------------------------------------------- fold

    /// Get-or-create a task node by id. Out-of-order tolerance: an event that
    /// references an id we haven't `add`ed yet (a `dep`/`in`/`setState` whose
    /// endpoints precede their `add`) creates a **placeholder** node (empty
    /// title, default state). A later `add` fills it in. We tolerate rather than
    /// require add-first because a textual log union-merge can legitimately
    /// interleave lines from two worktrees out of add-order, and rejecting that
    /// would make a merge-safe log unloadable.
    fn ensureNode(self: *Store, id: Ulid) !*Task {
        const gop = try self.tasks.getOrPut(self.gpa, key(id));
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .id = id };
        }
        return gop.value_ptr;
    }

    /// The task id a last-write-wins SCALAR event targets, or null for every
    /// other op. Only these can REVERT a task by arriving late: an edge, tag or
    /// docref event is additive (or a tombstone that wins regardless of order),
    /// so a stale one converges to the same state and must never be withheld —
    /// withholding it would silently drop a lane's real work. See
    /// `supersededBy`.
    fn scalarTarget(ev: Event) ?Ulid {
        return switch (ev) {
            .add => |x| x.id,
            .setState => |x| x.id,
            .setTitle => |x| x.id,
            .setBody => |x| x.id,
            .appendBody => |x| x.id,
            .setPriority => |x| x.id,
            .setShort => |x| x.id,
            .release => |x| x.id,
            .setRuling => |x| x.id,
            else => null,
        };
    }

    /// Non-null iff this event is provably older than the snapshot's own value
    /// for the task it targets — i.e. a resurrection, not new work. Returns the
    /// task id (for reporting).
    ///
    /// The judgment rests on the disjoint-writer rule (design.md "merge
    /// model"): two writers never mutate the SAME task, so for a task the
    /// snapshot already knows, any log event with a `ts` older than that task's
    /// watermark cannot be a concurrent edit — it can only be an event a
    /// `compact` already folded, union-merged back in by a lane whose base
    /// predates it. `ts == 0` (legacy, no timestamp) is never judged, and a task
    /// with no watermark (legacy snapshot, or one written before this existed) is
    /// never judged either — both fall through to the old behavior.
    ///
    /// An id the snapshot does NOT know is deliberately not judged: a GC'd task
    /// and a task that never existed are indistinguishable once compaction has
    /// erased the former, so an event for an unknown id is applied and — if no
    /// `add` ever accompanies it — surfaces through `ghost_tasks` instead.
    fn supersededBy(self: *Store, ev: Event) ?Ulid {
        const ts = model.eventTs(ev);
        if (ts == 0) return null;
        const id = scalarTarget(ev) orelse return null;
        const t = self.tasks.get(key(id)) orelse return null;
        if (t.watermark == 0 or ts >= t.watermark) return null;
        return id;
    }

    /// Track the newest `ts` seen, globally and per task, so `compact` can stamp
    /// each task's watermark. Runs for every applied event, replay and append
    /// alike.
    fn noteTs(self: *Store, ev: Event) !void {
        const ts = model.eventTs(ev);
        if (ts == 0) return;
        if (ts > self.max_event_ts) self.max_event_ts = ts;
        // An edge event touches two tasks, but the watermark only ever gates
        // SCALAR ops (see `scalarTarget`), so stamping either endpoint would
        // raise a bar nothing checks. Left alone deliberately (`raises` and
        // `unraises` likewise). `in` and `setDocPath` track their own keys.
        switch (ev) {
            .in => |x| return self.noteKey(pairKey(x.task, x.arc), ts),
            .setDocPath => |x| return self.noteKey(docKey(x.doc_id), ts),
            .dep, .undep, .unin, .raises, .unraises => return,
            // Every op that targets one task. Listed, not `else`, so a new op
            // is a compile error here and must be classified.
            .add, .setState, .setPriority, .tag, .untag, .docref, .undocref, .setTitle, .setBody, .appendBody, .setRuling, .setShort, .release, .arcDeclare, .arcStanding, .decisionDeclare => {},
        }
        const id = model.eventTaskIds(ev)[0].?;
        const t = try self.ensureNode(id);
        if (ts > t.last_ts) t.last_ts = ts;
    }

    /// What `applyEdge` did to the edge lists, enough to undo it.
    const EdgeEffect = union(enum) {
        /// A dedup or a tombstoned edge: nothing changed.
        none,
        /// A new list entry (the tail of `needs` or `ins`).
        added,
        /// A repeat `in` that rewrote `seq`; the old value.
        seq_updated: i32,
    };

    /// The edge half of `apply` for a `dep`/`in` event: the tombstone check,
    /// the dedup, and the list/set update, with no node creation and no ts
    /// bookkeeping. Split out so a write can place its edges tentatively,
    /// cycle-check them and undo them (`undoEdge`) before anything is
    /// written, without touching tasks or `key_ts`.
    fn applyEdge(self: *Store, ev: Event) !EdgeEffect {
        switch (ev) {
            .dep => |x| {
                self.dropGraphIndex();
                // Tombstone check: if an `undep` for this edge exists (in any
                // fold-order position), the edge stays absent: tombstone beats add.
                if (self.dep_tombstones.contains(edgeKey(x.from, x.to))) return .none;
                const gop = try self.needs_set.getOrPut(self.gpa, edgeKey(x.from, x.to));
                if (gop.found_existing) return .none; // dedup
                errdefer _ = self.needs_set.remove(gop.key_ptr.*);
                try self.needs.append(self.gpa, .{ .from = x.from, .to = x.to });
                return .added;
            },
            .in => |x| {
                self.dropGraphIndex();
                // Exact mirror of `dep`'s tombstone check, for `unin`.
                if (self.in_tombstones.contains(edgeKey(x.task, x.arc))) return .none;
                // An `in` (task,arc) pair is a set member; a repeat updates seq
                // (last-write-wins on the priority attribute, idempotent on replay).
                const gop = try self.ins_index.getOrPut(self.gpa, edgeKey(x.task, x.arc));
                if (gop.found_existing) {
                    const old = self.ins.items[gop.value_ptr.*].seq;
                    self.ins.items[gop.value_ptr.*].seq = x.seq;
                    return .{ .seq_updated = old };
                }
                errdefer _ = self.ins_index.remove(gop.key_ptr.*);
                gop.value_ptr.* = self.ins.items.len;
                try self.ins.append(self.gpa, .{ .task = x.task, .arc = x.arc, .seq = x.seq });
                return .added;
            },
            else => unreachable,
        }
    }

    /// Undo what `applyEdge` just did for `ev`. Undos must run newest first.
    fn undoEdge(self: *Store, ev: Event, eff: EdgeEffect) void {
        switch (eff) {
            .none => {},
            .added => switch (ev) {
                .dep => self.popNeeds(),
                .in => self.popIns(),
                else => unreachable,
            },
            .seq_updated => |old| {
                self.dropGraphIndex();
                const x = ev.in;
                const idx = self.ins_index.get(edgeKey(x.task, x.arc)).?;
                self.ins.items[idx].seq = old;
            },
        }
    }

    /// Apply one event to in-memory state. Idempotent where the doc requires:
    /// re-applying `add`/`setState`/`setPriority` for the same id converges to
    /// the same value; a duplicate `dep`/`in`/`tag`/`docref` is de-duplicated so
    /// replaying a log twice is a no-op.
    pub fn apply(self: *Store, ev: Event) !void {
        try self.noteTs(ev);
        switch (ev) {
            .add => |x| {
                const t = try self.ensureNode(x.id);
                t.has_add = true; // no longer a placeholder — see `ghost_tasks`
                // A snapshot `add` carries the task's watermark; a log `add`
                // never does (`wm` defaults to 0), so this only ever tightens.
                if (x.wm > t.watermark) t.watermark = x.wm;
                // Last add wins for scalar fields (idempotent for a replay; a
                // genuine re-add with new text is a deliberate overwrite).
                t.title = try self.a().dupe(u8, x.title);
                t.body = try self.a().dupe(u8, x.body);
                // A snapshot add carries the exact body time; a log add's own
                // ts is the body time. Empty body writes nothing.
                if (x.body.len != 0) t.body_ts = @max(t.body_ts, if (x.body_ts != 0) x.body_ts else x.ts);
                // Reset tags to exactly the add's set (idempotent on replay).
                t.tags = .empty;
                self.dropGraphIndex(); // an `arc:` tag gained or lost here moves `arcs_of`
                for (x.tags) |tg| try t.tags.append(self.a(), try self.a().dupe(u8, tg));
                // Freeze the short id carried on this add (mint time, or a
                // compact's re-canonicalized add carrying the already-frozen
                // value forward). null means "never frozen" — display falls
                // back to the dynamic computation. See `Task.short`.
                t.short = if (x.short) |s| try self.checkedShort(x.id, s) else null;
            },
            .setState => |x| {
                const t = try self.ensureNode(x.id);
                if (x.state == .claimed) {
                    // A lease only ever takes OPEN work. Reaching anything else
                    // means a merge delivered it after the task moved on (a
                    // lane's submission, a close) — the lease is stale.
                    if (t.state != .open) return;
                    t.holder = if (x.holder) |h| try self.a().dupe(u8, h) else null;
                    t.lease_ts = x.ts;
                } else {
                    t.holder = null;
                    t.lease_ts = 0;
                }
                t.state = x.state;
                t.state_ts = x.ts;
            },
            .release => |x| {
                const t = try self.ensureNode(x.id);
                if (t.state != .claimed) return;
                const h = t.holder orelse return;
                if (!std.mem.eql(u8, h, x.holder)) return;
                t.state = .open;
                t.holder = null;
                t.lease_ts = 0;
            },
            .setPriority => |x| {
                const t = try self.ensureNode(x.id);
                t.priority = x.priority;
            },
            .setRuling => |x| {
                // Last-write-wins scalar, like setPriority. The strings are
                // copied into the arena: the event's own buffers die with it.
                const t = try self.ensureNode(x.id);
                t.ruled_by = try self.a().dupe(u8, x.by);
                const cs = try self.a().alloc([]const u8, x.cites.len);
                for (x.cites, 0..) |c, i| cs[i] = try self.a().dupe(u8, c);
                t.cites = cs;
            },
            .tag => |x| {
                const t = try self.ensureNode(x.id);
                for (t.tags.items) |existing| {
                    if (std.mem.eql(u8, existing, x.tag)) return; // dedup
                }
                try t.tags.append(self.a(), try self.a().dupe(u8, x.tag));
                if (std.mem.startsWith(u8, x.tag, "arc:")) self.dropGraphIndex();
            },
            .docref => |x| {
                const t = try self.ensureNode(x.id);
                for (t.docrefs.items) |dr| {
                    const same_doc = std.mem.eql(u8, dr.doc_id, x.doc_id);
                    const same_sec = (dr.section_id == null and x.section_id == null) or
                        (dr.section_id != null and x.section_id != null and
                            std.mem.eql(u8, dr.section_id.?, x.section_id.?));
                    if (same_doc and same_sec) return; // dedup
                }
                try t.docrefs.append(self.a(), .{
                    .doc_id = try self.a().dupe(u8, x.doc_id),
                    .section_id = if (x.section_id) |s| try self.a().dupe(u8, s) else null,
                });
            },
            .dep => |x| {
                _ = try self.ensureNode(x.from);
                _ = try self.ensureNode(x.to);
                _ = try self.applyEdge(ev);
            },
            .in => |x| {
                _ = try self.ensureNode(x.task);
                _ = try self.ensureNode(x.arc);
                _ = try self.applyEdge(ev);
            },
            .setDocPath => |x| {
                // Empty path = tombstone (`trk doc unset`): remove the mapping so
                // docPath/list see it as never-registered. Same last-write-wins
                // fold as a set; serializeState simply never emits a removed
                // entry, so compaction GCs the tombstone for free.
                if (x.path.len == 0) {
                    _ = self.doc_paths.remove(x.doc_id);
                    return;
                }
                // Last-write-wins: dup both key and value into the arena each time.
                // The old arena strings are never freed (arena-only), which is fine.
                const k = try self.a().dupe(u8, x.doc_id);
                const v = try self.a().dupe(u8, x.path);
                try self.doc_paths.put(self.gpa, k, v);
            },
            .setTitle => |x| {
                const t = try self.ensureNode(x.id);
                t.title = try self.a().dupe(u8, x.title);
            },
            .setBody => |x| {
                const t = try self.ensureNode(x.id);
                t.body = try self.a().dupe(u8, x.body);
                t.body_ts = @max(t.body_ts, x.ts);
            },
            .appendBody => |x| {
                const t = try self.ensureNode(x.id);
                t.body = try appendedBody(self.a(), t.body, x.text);
                t.body_ts = @max(t.body_ts, x.ts);
            },
            .untag => |x| {
                const t = try self.ensureNode(x.id);
                // Find and remove the tag if present. Shift-remove to preserve order.
                var idx: ?usize = null;
                for (t.tags.items, 0..) |tg, i| {
                    if (std.mem.eql(u8, tg, x.tag)) {
                        idx = i;
                        break;
                    }
                }
                if (idx) |i| _ = t.tags.orderedRemove(i);
                if (std.mem.startsWith(u8, x.tag, "arc:")) self.dropGraphIndex();
            },
            .undocref => |x| {
                const t = try self.ensureNode(x.id);
                // Remove EVERY ref to this doc_id, section or not. The removal
                // verb takes a doc id (the caller cannot always know which
                // sections got attached), and a task's refs to one doc differ
                // only by section — so "drop the ref to this doc" is the whole
                // operation. Shift-remove back-to-front to keep order stable.
                var i = t.docrefs.items.len;
                while (i > 0) {
                    i -= 1;
                    if (std.mem.eql(u8, t.docrefs.items[i].doc_id, x.doc_id))
                        _ = t.docrefs.orderedRemove(i);
                }
            },
            .undep => |x| {
                self.dropGraphIndex();
                // Record the tombstone so a later `dep` for the same edge (in
                // union-merge order) is blocked. This makes the tombstone win
                // regardless of which event appears first in the merged log.
                try self.dep_tombstones.put(self.gpa, edgeKey(x.from, x.to), {});
                // Also remove the edge if it is already present in the needs list
                // (handles the case where the `dep` precedes the `undep` in fold order).
                // The set says whether the edge is present, so the O(E) scan
                // (needed to keep list order) only runs for a real removal.
                if (self.needs_set.remove(edgeKey(x.from, x.to))) {
                    if (self.defer_edge_removal) {
                        self.dead_edge_slots += 1;
                        return;
                    }
                    for (self.needs.items, 0..) |e, i| {
                        self.edge_scan_steps += 1;
                        if (e.from.eql(x.from) and e.to.eql(x.to)) {
                            _ = self.needs.orderedRemove(i);
                            break;
                        }
                    }
                }
            },
            .unin => |x| {
                self.dropGraphIndex();
                // Exact mirror of `undep`, for the `in` edge kind: record the
                // tombstone (so a later `in` for the same pair, in union-merge
                // order, is blocked regardless of append order), then also
                // remove the edge if already present (handles the case where
                // the `in` precedes the `unin` in fold order).
                try self.in_tombstones.put(self.gpa, edgeKey(x.task, x.arc), {});
                if (self.ins_index.fetchRemove(edgeKey(x.task, x.arc))) |kv| {
                    if (self.defer_edge_removal) {
                        self.dead_edge_slots += 1;
                        return;
                    }
                    const i = kv.value;
                    _ = self.ins.orderedRemove(i);
                    // Later entries shifted down one slot; re-point them.
                    for (self.ins.items[i..], i..) |e, j| {
                        self.edge_scan_steps += 1;
                        self.ins_index.getPtr(edgeKey(e.task, e.arc)).?.* = j;
                    }
                }
            },
            .arcDeclare => |x| {
                // Out-of-order tolerance like dep/in: a declare for an id we
                // haven't `add`ed yet creates the placeholder.
                _ = try self.ensureNode(x.id);
                self.dropGraphIndex(); // `arcs_of` indexes every arc root
                if (x.declared) {
                    try self.declared_arcs.put(self.gpa, key(x.id), {});
                } else {
                    _ = self.declared_arcs.remove(key(x.id));
                }
            },
            .decisionDeclare => |x| {
                // Out-of-order tolerance like arcDeclare/dep/in: a declaration
                // for an id we haven't `add`ed yet creates the placeholder.
                _ = try self.ensureNode(x.id);
                if (x.declared) {
                    try self.declared_decisions.put(self.gpa, key(x.id), {});
                } else {
                    _ = self.declared_decisions.remove(key(x.id));
                }
            },
            .raises => |x| {
                // Exact mirror of `dep`/`in`: dedup, and a tombstone for the
                // pair beats this add regardless of fold order.
                _ = try self.ensureNode(x.task);
                _ = try self.ensureNode(x.decision);
                if (self.raises_tombstones.contains(edgeKey(x.task, x.decision))) return;
                const gop = try self.raises_set.getOrPut(self.gpa, edgeKey(x.task, x.decision));
                if (gop.found_existing) return;
                errdefer _ = self.raises_set.remove(gop.key_ptr.*);
                try self.raises_edges.append(self.gpa, .{ .task = x.task, .decision = x.decision });
            },
            .unraises => |x| {
                // Exact mirror of `undep`/`unin`. Deliberately does NOT
                // `ensureNode`: a removal must never mint a ghost.
                try self.raises_tombstones.put(self.gpa, edgeKey(x.task, x.decision), {});
                if (self.raises_set.remove(edgeKey(x.task, x.decision))) {
                    if (self.defer_edge_removal) {
                        self.dead_edge_slots += 1;
                        return;
                    }
                    for (self.raises_edges.items, 0..) |e, i| {
                        self.edge_scan_steps += 1;
                        if (e.task.eql(x.task) and e.decision.eql(x.decision)) {
                            _ = self.raises_edges.orderedRemove(i);
                            break;
                        }
                    }
                }
            },
            .arcStanding => |x| {
                // Out-of-order tolerance like arcDeclare/dep/in.
                _ = try self.ensureNode(x.id);
                if (x.standing) {
                    try self.standing_arcs.put(self.gpa, key(x.id), {});
                } else {
                    _ = self.standing_arcs.remove(key(x.id));
                }
            },
            .setShort => |x| {
                const t = try self.ensureNode(x.id);
                if (try self.checkedShort(x.id, x.short)) |s| t.short = s;
            },
        }
    }

    /// Replay snapshot (if present) then the log, then verify the DAG invariant.
    /// One-shot per Store (`error.AlreadyLoaded` on a second call): a re-fold
    /// would re-apply every body delta; reload by opening a fresh Store.
    /// A cycle anywhere in the folded `needs` set is a loud `error.DependencyCycle`
    /// — re-checked here (not only on append) because a merge could introduce a
    /// cycle neither side had.
    ///
    /// A self-wait cycle mediated by `in` (arc membership) — e.g. a task that
    /// `needs` its own arc — is a DIFFERENT case: `append` refuses to ever
    /// CREATE one going forward (`combinedReaches`, below), but a log that
    /// predates this check, or was hand-edited/badly merged, may already
    /// carry one. Refusing to load it would brick an already-affected repo,
    /// which is strictly worse than the bug (a real repo was found in
    /// exactly this state — see `docs/design.md` "Arc-as-prereq"). So this
    /// is a WARNING, not a load failure: EVERY such pair found is collected
    /// into `self_wait_cycles` and surfaced by main.zig; `load` still
    /// succeeds. Union-merge is exactly why this must run at load time and
    /// not only at append time: two parallel worktrees can each append an
    /// edge that is individually acyclic from that writer's own local view
    /// (one adds `t needs arc`, the other adds `t in arc`, neither sees the
    /// other's edge) — `append`'s incremental gate cannot catch a cycle
    /// that only exists in the UNION of two logs neither writer held
    /// locally; the full rescan here is the check that cannot be evaded by
    /// that race (see store_test.zig's union-merge self-wait test).
    ///
    /// A line whose `op` is not in THIS binary's `model.Op` is likewise
    /// non-fatal by default (01KYT2QET) — skipped and collected into
    /// `skipped_unknown_ops` for main.zig to warn about, rather than failing
    /// the whole load. See that field's doc comment for the safety argument
    /// and the `"breaking"` escape hatch a future op can opt into.
    pub fn load(self: *Store) !void {
        return self.loadThrough(null);
    }

    /// `load`, reading `log.jsonl` through `held` when given: an already-locked
    /// handle, instead of opening (and shared-locking) it again. Compact's
    /// verify passes the new log it holds exclusively; on Windows an exclusive
    /// lock is mandatory, so a second handle could not read it.
    fn loadThrough(self: *Store, held: ?Io.File) !void {
        // One-shot: a second fold would re-apply every `appendBody` delta
        // (bodies double) and keep the first fold's config. A caller that
        // wants fresh state opens a fresh Store. Set before the fold, so a
        // load that failed partway is not retried onto its half-built state.
        if (self.loaded) return error.AlreadyLoaded;
        self.loaded = true;
        const pair = try self.readSnapshotAndLog(&self.snap_ident, &self.log_ident, held);
        defer if (pair.snap) |b| self.gpa.free(b);
        defer if (pair.log) |b| self.gpa.free(b);
        if (pair.snap) |b| try self.foldBytes(b, false, false);
        if (pair.log) |b| {
            try self.foldBytes(b, true, false);
            self.absorbLog(b);
        }
        try self.checkAcyclic();
        try self.collectGhostTasks();
        try self.findSelfWaitCycles(&self.self_wait_cycles);
        try self.loadConfig();
        try self.loadTombstones();
    }

    /// Fold `.tracker/tombstones.jsonl` into `self.tombstones` (01M2M2K1J).
    ///
    /// Best-effort in the same sense as `loadConfig`: an absent file is the
    /// normal state of a store that has never compacted, and a line this binary
    /// cannot parse is SKIPPED rather than failing the load — the index is a
    /// recovery aid, and a verb must never become unrunnable because one
    /// tombstone line is malformed. Losing a line costs a resolvable citation;
    /// failing the load costs the whole tracker.
    ///
    /// Last line wins per id: the file is union-merged, so the same id can
    /// legitimately appear twice (two branches each compacted it), and a
    /// `--rebuild` record can be superseded by a real one.
    pub fn loadTombstones(self: *Store) !void {
        self.tombstones.clearRetainingCapacity();
        self.tombstone_index.clearRetainingCapacity();
        self.amend_conflicts.clearRetainingCapacity();

        var sub = self.dir.openDir(self.io, tracker_subdir, .{}) catch return;
        defer sub.close(self.io);
        const bytes = sub.readFileAlloc(self.io, tombstones_name, self.gpa, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.FileNotFound => return,
            else => {
                self.tombstones_unreadable = true;
                return;
            },
        };
        defer self.gpa.free(bytes);

        var amends: std.ArrayList(TombstoneAmend) = .empty;
        defer amends.deinit(self.gpa);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            if (std.mem.find(u8, line, amend_op) != null) {
                // A title merely MENTIONING the op falls through to the
                // tombstone parse: only a real amend line is consumed here.
                const am = self.parseTombstoneAmend(line) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => null,
                };
                if (am) |amend| {
                    try amends.append(self.gpa, amend);
                    continue;
                }
            }
            const parsed = self.parseTombstone(line) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => continue,
            };
            const t = parsed orelse continue;
            const gop = try self.tombstone_index.getOrPut(self.gpa, key(t.id));
            if (gop.found_existing) {
                self.tombstones.items[gop.value_ptr.*] = t;
            } else {
                gop.value_ptr.* = self.tombstones.items.len;
                try self.tombstones.append(self.gpa, t);
            }
        }

        std.sort.pdq(Tombstone, self.tombstones.items, {}, tombstoneLessThan);
        // The sort moved rows, so every index in the map is now wrong. Rebuild
        // it from the sorted order rather than sorting a parallel structure —
        // a stale index here would silently resolve one id to another's record,
        // which is a worse failure than the one this whole file exists to fix.
        self.tombstone_index.clearRetainingCapacity();
        for (self.tombstones.items, 0..) |t, i|
            try self.tombstone_index.put(self.gpa, key(t.id), i);

        // Amends fold LAST and in a fixed order (01M8NV484), so the result does
        // not depend on where a union-merge put their lines relative to the
        // `tombstone` lines or each other. An amend only fills a hole: it
        // applies to a declared decision whose own record carries no
        // `ruled_by`, so a later `--rebuild` that recovers the real one from
        // history, or a duplicate amend, changes nothing. The first amend in
        // `TombstoneAmend.lessThan` order wins; the rest find the hole filled.
        std.sort.pdq(TombstoneAmend, amends.items, {}, TombstoneAmend.lessThan);
        for (amends.items) |am| {
            const idx = self.tombstone_index.get(key(am.id)) orelse continue;
            const t = &self.tombstones.items[idx];
            if (!t.isRuledDecision()) continue;
            if (t.ruled_by) |kept| {
                // Own record (never displaced) or an earlier amend. Only an
                // earlier AMEND naming a different ruler is a conflict worth a
                // warning; a duplicate or an own-record winner is expected.
                if (t.ruled_by_amended and !std.mem.eql(u8, kept, am.ruled_by))
                    try self.amend_conflicts.append(self.gpa, .{ .id = am.id, .kept = kept, .dropped = am.ruled_by });
                continue;
            }
            t.ruled_by = am.ruled_by;
            t.cites = am.cites;
            t.ruled_by_amended = true;
        }
    }

    const amend_op = "tombstone-amend";
    const tombstone_op = "tombstone";
    /// How every `tombstone-bodies.jsonl` line opens (`emitTombstoneBody` writes it, `bodyLineId` reads it).
    const body_line_open = "{\"id\":\"";

    /// The tombstone for exactly `id` (O(1)), or null.
    pub fn tombstoneFor(self: *const Store, id: Ulid) ?*const Tombstone {
        const idx = self.tombstone_index.get(key(id)) orelse return null;
        return &self.tombstones.items[idx];
    }

    /// The sibling lockfile every writer of `tombstones.jsonl` and
    /// `tombstone-bodies.jsonl` serializes on. Not a lock on either file: both
    /// are replaced by `atomicWrite`'s rename, and a waiter holding the OLD
    /// inode's lock would then write to an orphan. `log.jsonl` cannot serve
    /// either, since `compact` renames it too. The name matches the
    /// `.*.tmp.*` pattern already in every store's `.tracker/.gitignore`, so
    /// it is never committed, even by a store that predates this file.
    pub const tombstone_lock_name = ".tombstones.tmp.lock";

    /// NTSTATUS values (raw, so the classifier is testable off Windows) that
    /// mean "this filesystem has no byte-range locks": the 9P redirector under
    /// `\\wsl$` answers NtLockFile with NOT_IMPLEMENTED.
    const status_not_implemented: u32 = 0xC0000002;
    const status_not_supported: u32 = 0xC00000BB;
    const status_invalid_device_request: u32 = 0xC0000010;

    /// Windows: does this NTSTATUS mean "this filesystem cannot lock"? Only
    /// the three above; anything else is a real failure, not a license to
    /// unlock. (POSIX is classified by `lockFailure`.)
    pub fn lockUnsupported(status: u32) bool {
        return status == status_not_implemented or status == status_not_supported or status == status_invalid_device_request;
    }

    /// Windows: NtLockFile directly, length 1, blocking, on byte
    /// `windows_lock_offset`. Through `File.lock` an unsupported lock arrives
    /// as `error.Unexpected`, and std's `unexpectedStatus` prints an
    /// "error.Unexpected NTSTATUS=" trace in Debug on every read.
    fn windowsLock(f: Io.File, l: Io.File.Lock) LockError!bool {
        const w = std.os.windows;
        const off: w.LARGE_INTEGER = windows_lock_offset;
        const len: w.LARGE_INTEGER = 1;
        var iosb: w.IO_STATUS_BLOCK = undefined;
        while (true) {
            const st = w.ntdll.NtLockFile(f.handle, null, null, null, &iosb, &off, &len, null, .FALSE, .fromBool(l == .exclusive));
            switch (try lockStatus(@backingInt(st))) {
                .held => return true,
                .retry => continue,
                .unsupported => return false,
            }
        }
    }

    /// The byte every Windows lock covers: far past any real log, never on
    /// its data. Windows byte-range locks are mandatory, so a lock on byte 0
    /// (std's `fileLock` range, and trk's until 01M9TZH9K) failed any other
    /// process's plain read of the file's start while trk held it. Locking
    /// past EOF is allowed. A trk that still locks byte 0 does not exclude
    /// this one: never run both against one Windows store.
    pub const windows_lock_offset: i64 = 1 << 62;

    /// `windowsLock`'s reading of one NtLockFile NTSTATUS. Pure, so the
    /// mapping (INSUFFICIENT_RESOURCES above all, the one hard error with its
    /// own message) is tested on every host.
    pub fn lockStatus(status: u32) LockError!enum { held, retry, unsupported } {
        return switch (status) {
            status_success => .held,
            status_cancelled => .retry,
            status_insufficient_resources => error.LockResourcesExhausted,
            else => if (lockUnsupported(status)) .unsupported else error.Unexpected,
        };
    }
    const status_success: u32 = @backingInt(std.os.windows.NTSTATUS.SUCCESS);
    const status_cancelled: u32 = @backingInt(std.os.windows.NTSTATUS.CANCELLED);
    const status_insufficient_resources: u32 = @backingInt(std.os.windows.NTSTATUS.INSUFFICIENT_RESOURCES);

    /// Lock an already-open file (opened with `.lock = .none`, so an
    /// unsupported lock is told apart from a failed open). True when held;
    /// false when the filesystem cannot lock; any other failure propagates.
    /// The same error set on every platform.
    fn tryLockFile(self: *Store, f: Io.File, l: Io.File.Lock) LockError!bool {
        if (builtin.is_test and self.force_lock_unsupported) return false;
        if (builtin.is_test) if (test_lock_exhausted) |k| if (k == l) return error.LockResourcesExhausted;
        if (builtin.target.os.tag == .windows) return windowsLock(f, l);
        f.lock(self.io, l) catch |e| return lockFailure(e);
        return true;
    }

    /// Test hook: every lock of this kind fails with `LockResourcesExhausted`,
    /// as Windows' INSUFFICIENT_RESOURCES does (`windowsLock`), so the message
    /// and exit code downstream of it are pinned off Windows. `.shared` fails
    /// a load, `.exclusive` a write session. A global, unlike the per-Store
    /// `force_lock_unsupported`, because `select.invoke` and the MCP server open
    /// their own Store; a test sets it and `defer`s it back to null.
    pub var test_lock_exhausted: if (builtin.is_test) ?Io.File.Lock else void = if (builtin.is_test) null else {};

    /// Could a lock of kind `l` be taken on `f` right now? Never blocks; a
    /// lock it gets is released before it returns. Takes trk's own lock
    /// (Windows: `windows_lock_offset`), so it sees what trk holds where std's
    /// `File.tryLock` (byte 0 on Windows) would not. For tests and probes;
    /// trk itself always waits (`tryLockFile`).
    pub fn probeLock(io: Io, f: Io.File, l: Io.File.Lock) LockError!bool {
        if (builtin.target.os.tag != .windows) {
            if (!(f.tryLock(io, l) catch |e| return lockFailure(e))) return false;
            f.unlock(io);
            return true;
        }
        const w = std.os.windows;
        const off: w.LARGE_INTEGER = windows_lock_offset;
        const len: w.LARGE_INTEGER = 1;
        var iosb: w.IO_STATUS_BLOCK = undefined;
        const st = w.ntdll.NtLockFile(f.handle, null, null, null, &iosb, &off, &len, null, .TRUE, .fromBool(l == .exclusive));
        if (st == .LOCK_NOT_GRANTED) return false;
        switch (try lockStatus(@backingInt(st))) {
            .held => {
                _ = w.ntdll.NtUnlockFile(f.handle, &iosb, &off, &len, 0);
                return true;
            },
            .retry, .unsupported => return false,
        }
    }

    /// Every error `tryLockFile` can raise.
    pub const LockError = error{ LockResourcesExhausted, Unexpected } || Io.Cancelable;

    /// POSIX `File.lock` failure -> `tryLockFile`'s result: false for "cannot
    /// lock here" (EOPNOTSUPP -> `FileLocksUnsupported`, and ENOLCK ->
    /// `SystemResources`, which lockless NFS mounts report); the rest propagate.
    /// Windows' INSUFFICIENT_RESOURCES is deliberately NOT mapped the same way
    /// (`windowsLock`).
    pub fn lockFailure(e: Io.File.LockError) LockError!bool {
        return switch (e) {
            error.FileLocksUnsupported, error.SystemResources => false,
            error.Canceled, error.Unexpected => |x| x,
        };
    }

    /// An exclusive lock for a writer: `LocksUnsupported` rather than ever
    /// writing unlocked. The caller closes `f` on failure.
    fn lockExclusive(self: *Store, f: Io.File) !void {
        if (builtin.is_test) if (self.test_before_lock) |h| h.run(h.ctx);
        if (!try self.tryLockFile(f, .exclusive)) return error.LocksUnsupported;
    }

    /// Take the tombstone write lock (exclusive, blocking) unless this Store
    /// already holds it. Caller: `defer if (lk) |*f| f.close(self.io);`.
    fn lockTombstones(self: *Store, sub: Io.Dir) !?Io.File {
        if (self.tomb_lock_held) return null;
        const f = try sub.createFile(self.io, tombstone_lock_name, .{
            .read = true,
            .truncate = false,
            .lock = .none,
        });
        errdefer f.close(self.io);
        try self.lockExclusive(f);
        return f;
    }

    fn parseTombstoneAmend(self: *Store, line: []const u8) !?TombstoneAmend {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, line, .{});
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const op = switch (root.get("op") orelse return null) {
            .string => |str| str,
            else => return null,
        };
        if (!std.mem.eql(u8, op, amend_op)) return null;
        const id = ulid.parse(switch (root.get("id") orelse return null) {
            .string => |str| str,
            else => return null,
        }) catch return null;
        const by = switch (root.get("ruled_by") orelse return null) {
            .string => |str| try self.a().dupe(u8, str),
            else => return null,
        };
        var am: TombstoneAmend = .{ .id = id, .ruled_by = by };
        if (root.get("ts")) |v| switch (v) {
            .integer => |n| am.ts = n,
            else => {},
        };
        am.cites = try self.parseCites(root);
        return am;
    }

    /// A record's `cites` array (string elements, arena-owned), or none when
    /// absent or not an array.
    fn parseCites(self: *Store, root: std.json.ObjectMap) ![]const []const u8 {
        const v = root.get("cites") orelse return &.{};
        const arr = switch (v) {
            .array => |x| x,
            else => return &.{},
        };
        var cs: std.ArrayList([]const u8) = .empty;
        for (arr.items) |el| switch (el) {
            .string => |str| try cs.append(self.a(), try self.a().dupe(u8, str)),
            else => {},
        };
        return cs.items;
    }

    /// Append one `tombstone-amend` line (01M8NV484) to `tombstones.jsonl`: the
    /// `ruled_by`/`cites` a compacted decision never recorded. Same
    /// read-modify-atomicWrite as `appendTombstones`, and like it only ever
    /// ADDS a line: `compact` and `--rebuild` both carry existing lines through
    /// untouched, which is why an amend survives them. Carries no body. The
    /// caller checks the id is a compacted declared decision; whether it already
    /// has a `ruled_by` is decided HERE, under the lock, against a fresh read of
    /// the index (`error.AlreadyRuled`), since two stampers that both loaded
    /// before either wrote would otherwise both append. Reloading the index
    /// invalidates every `*const Tombstone` the caller holds.
    pub fn appendTombstoneAmend(self: *Store, sub: Io.Dir, am: TombstoneAmend) !void {
        var lk = try self.lockTombstones(sub);
        defer if (lk) |*f| f.close(self.io);
        if (lk != null) try self.loadTombstones();
        if (self.tombstone_index.get(key(am.id))) |idx| {
            if (self.tombstones.items[idx].ruled_by != null) return error.AlreadyRuled;
        }
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.gpa);
        try line.appendSlice(self.gpa, "{\"op\":\"" ++ amend_op ++ "\",\"id\":\"");
        try line.appendSlice(self.gpa, &am.id.text);
        try line.appendSlice(self.gpa, "\",\"ruled_by\":");
        try codec.writeJsonString(&line, self.gpa, am.ruled_by);
        if (am.cites.len != 0) {
            try line.appendSlice(self.gpa, ",\"cites\":[");
            for (am.cites, 0..) |c, i| {
                if (i != 0) try line.append(self.gpa, ',');
                try codec.writeJsonString(&line, self.gpa, c);
            }
            try line.append(self.gpa, ']');
        }
        try line.print(self.gpa, ",\"ts\":{d}}}\n", .{am.ts});

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try self.seedAppend(sub, tombstones_name, &out);
        try out.appendSlice(self.gpa, line.items);
        try self.atomicWrite(sub, tombstones_name, out.items);
    }

    fn tombstoneLessThan(_: void, lhs: Tombstone, rhs: Tombstone) bool {
        return std.mem.lessThan(u8, &lhs.id.text, &rhs.id.text);
    }

    /// Decode one tombstone line. Returns null (not an error) for a line that
    /// parses as JSON but is not a tombstone — the file's own forward-compat
    /// slack, mirroring `json_codec`'s unknown-op contract. Strings are
    /// arena-dup'd so they outlive the parse tree.
    fn parseTombstone(self: *Store, line: []const u8) !?Tombstone {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, line, .{});
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const op = switch (root.get("op") orelse return null) {
            .string => |s| s,
            else => return null,
        };
        if (!std.mem.eql(u8, op, tombstone_op)) return null;
        const id_s = switch (root.get("id") orelse return null) {
            .string => |s| s,
            else => return null,
        };
        const id = ulid.parse(id_s) catch return null;

        var t: Tombstone = .{ .id = id };
        if (root.get("short")) |v| switch (v) {
            .string => |s| t.short = try self.checkedShort(id, s),
            else => {},
        };
        if (root.get("title")) |v| switch (v) {
            .string => |s| t.title = try self.a().dupe(u8, s),
            else => {},
        };
        if (root.get("reason")) |v| switch (v) {
            .string => |s| t.reason = try Tombstone.Reason.parse(self.a(), s),
            else => {},
        };
        if (root.get("src")) |v| switch (v) {
            .string => |s| t.src = try Tombstone.Src.parse(self.a(), s),
            else => {},
        };
        if (root.get("ts")) |v| switch (v) {
            .integer => |n| t.ts = n,
            else => {},
        };
        if (root.get("arcs")) |v| switch (v) {
            .array => |arr| {
                var arcs: std.ArrayList(Ulid) = .empty;
                for (arr.items) |el| switch (el) {
                    .string => |s| try arcs.append(self.a(), ulid.parse(s) catch continue),
                    else => {},
                };
                t.arcs = arcs.items;
            },
            else => {},
        };
        // Absent on every record written before `raised` existed — decoded as
        // empty, exactly like `arcs` on a pre-index record, so an old file
        // still loads.
        if (root.get("raised")) |v| switch (v) {
            .array => |arr| {
                var raised: std.ArrayList(Ulid) = .empty;
                for (arr.items) |el| switch (el) {
                    .string => |str| try raised.append(self.a(), ulid.parse(str) catch continue),
                    else => {},
                };
                t.raised = raised.items;
            },
            else => {},
        };
        // Absent on every record written before 01M8NRG4R: false/null/empty.
        if (root.get("decision")) |v| switch (v) {
            .bool => |b| {
                t.decision = Tombstone.Decision.of(b);
            },
            else => {},
        };
        if (root.get("ruled_by")) |v| switch (v) {
            .string => |str| t.ruled_by = try self.a().dupe(u8, str),
            else => {},
        };
        t.cites = try self.parseCites(root);
        return t;
    }

    /// Resolve a citation against the tombstone index — the dead half of
    /// `Cli.resolve`. Accepts a full id, a frozen short id, or any prefix of
    /// either, case-insensitively, so it answers for exactly the citation
    /// shapes the live resolver accepts.
    ///
    /// Never consulted BEFORE the live store: a live task and a tombstone for
    /// the same id cannot coexist (compact only entombs what it removes), but
    /// the ordering keeps that a property of the caller rather than a thing to
    /// trust, and keeps the common path free of this lookup entirely.
    pub fn lookupTombstone(self: *const Store, s: []const u8) TombstoneMatch {
        if (s.len == 0) return .none;
        // Exact tier first, same rule as `Cli.resolve` (01M2Y2JV5): a citation
        // that IS a tombstone's full id or frozen short names that one, however
        // many longer shorts extend it.
        if (self.exactTombstone(s)) |t| return .{ .one = t };
        var found: ?*const Tombstone = null;
        var n: usize = 0;
        for (self.tombstones.items) |*t| {
            const hit = citationMatches(s, &t.id.text) or
                (t.short != null and citationMatches(s, t.short.?));
            if (!hit) continue;
            n += 1;
            if (found == null) found = t;
        }
        if (n == 0) return .none;
        if (n > 1) return .{ .ambiguous = n };
        return .{ .one = found.? };
    }

    /// The tombstone whose full id or frozen short EQUALS `s` (case-
    /// insensitive), if exactly one does.
    pub fn exactTombstone(self: *const Store, s: []const u8) ?*const Tombstone {
        var found: ?*const Tombstone = null;
        for (self.tombstones.items) |*t| {
            const hit = std.ascii.eqlIgnoreCase(s, &t.id.text) or
                (t.short != null and std.ascii.eqlIgnoreCase(s, t.short.?));
            if (!hit) continue;
            if (found != null) return null;
            found = t;
        }
        return found;
    }

    /// Every tombstone naming `arc` among its memberships: the GRADUATED
    /// members of an arc (01M29P5T7).
    ///
    /// This is the only arc-membership fact that survives compaction, and it
    /// exists solely because `compact` writes the index BEFORE its destructive
    /// rewrite. `serializeState` drops every `in` edge with a collectable
    /// endpoint (its `gc_set`), so once an arc's members are collected the live
    /// store holds no edge connecting them to it at all — and every view that
    /// enumerates `ins` renders a fully-built arc exactly like one that was
    /// never sliced. That is the asymmetry this closes: `show` on a collected
    /// id at least answered COMPACTED, while `tree` on its arc answered with a
    /// well-formed, entirely unremarkable empty tree.
    ///
    /// Returns pointers INTO `self.tombstones`, valid until the next
    /// `loadTombstones`; the slice itself is caller-owned. Order is the index's
    /// own (ascending id = mint order), inherited from the sort in
    /// `loadTombstones` — a filtered scan of a sorted list is still sorted.
    pub fn compactedMembers(self: *const Store, gpa: std.mem.Allocator, arc: Ulid) ![]const *const Tombstone {
        var out: std.ArrayList(*const Tombstone) = .empty;
        errdefer out.deinit(gpa);
        for (self.tombstones.items) |*t| {
            for (t.arcs) |member_of| {
                if (!member_of.eql(arc)) continue;
                try out.append(gpa, t);
                break;
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Graduated-member count per arc, from ONE pass over the tombstone index:
    /// `compactedMembers(arc).len` for every arc at once, for a caller that
    /// asks it of many (the whole-forest `tree`). Same rule as
    /// `compactedMembers` (a tombstone counts once per arc it lists). Caller
    /// owns the map and deinits it with `gpa`.
    pub fn compactedCounts(self: *const Store, gpa: std.mem.Allocator) !std.AutoHashMapUnmanaged(Key, u32) {
        var m: std.AutoHashMapUnmanaged(Key, u32) = .empty;
        errdefer m.deinit(gpa);
        for (self.tombstones.items) |*t| {
            for (t.arcs, 0..) |arc_id, i| {
                var dup = false;
                for (t.arcs[0..i]) |b| {
                    if (b.eql(arc_id)) dup = true;
                }
                if (dup) continue;
                const gop = try m.getOrPut(gpa, key(arc_id));
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
        }
        return m;
    }

    /// Every COMPACTED task that had raised `decision` — the reverse lookup the
    /// task-side `Tombstone.raised` field exists for (01M2VFW5F). Exactly the
    /// shape `compactedMembers` uses for arcs, and for the same reason: a
    /// compacted raiser's `raises` edge is gone from the live graph, so a still-
    /// live decision can only recover its provenance from the entombed side.
    pub fn compactedRaisers(self: *const Store, gpa: std.mem.Allocator, decision: Ulid) ![]const *const Tombstone {
        var out: std.ArrayList(*const Tombstone) = .empty;
        errdefer out.deinit(gpa);
        for (self.tombstones.items) |*t| {
            for (t.raised) |d| {
                if (!d.eql(decision)) continue;
                try out.append(gpa, t);
                break;
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Case-insensitive "is `pfx` a prefix of `text`" (ids are upper-case
    /// canonical Crockford). The one prefix rule: `Cli.resolve` and the
    /// tombstone lookup both call it.
    pub fn citationMatches(pfx: []const u8, text: []const u8) bool {
        if (pfx.len > text.len) return false;
        for (pfx, text[0..pfx.len]) |p, c| {
            if (std.ascii.toUpper(p) != std.ascii.toUpper(c)) return false;
        }
        return true;
    }

    /// Append one tombstone line for `t` to `buf` (hand-rolled JSON,
    /// deterministic key order — same rule as the event codec).
    pub fn emitTombstone(self: *Store, buf: *std.ArrayList(u8), t: Tombstone) !void {
        try buf.appendSlice(self.gpa, "{\"op\":\"" ++ tombstone_op ++ "\",\"id\":\"");
        try buf.appendSlice(self.gpa, &t.id.text);
        try buf.appendSlice(self.gpa, "\",\"short\":");
        if (t.short) |s| try codec.writeJsonString(buf, self.gpa, s) else try buf.appendSlice(self.gpa, "null");
        try buf.appendSlice(self.gpa, ",\"title\":");
        try codec.writeJsonString(buf, self.gpa, t.title);
        try buf.appendSlice(self.gpa, ",\"reason\":");
        try codec.writeJsonString(buf, self.gpa, t.reason.token());
        try buf.appendSlice(self.gpa, ",\"arcs\":[");
        for (t.arcs, 0..) |arc, i| {
            if (i != 0) try buf.append(self.gpa, ',');
            try buf.append(self.gpa, '"');
            try buf.appendSlice(self.gpa, &arc.text);
            try buf.append(self.gpa, '"');
        }
        try buf.appendSlice(self.gpa, "],\"raised\":[");
        for (t.raised, 0..) |d, i| {
            if (i != 0) try buf.append(self.gpa, ',');
            try buf.append(self.gpa, '"');
            try buf.appendSlice(self.gpa, &d.text);
            try buf.append(self.gpa, '"');
        }
        try buf.append(self.gpa, ']');
        // Optional keys, emitted only when set so an ordinary tombstone's line
        // is byte-identical to one written before they existed.
        switch (t.decision) {
            .yes => try buf.appendSlice(self.gpa, ",\"decision\":true"),
            .no => try buf.appendSlice(self.gpa, ",\"decision\":false"),
            .unknown => {},
        }
        if (t.ruled_by) |by| {
            try buf.appendSlice(self.gpa, ",\"ruled_by\":");
            try codec.writeJsonString(buf, self.gpa, by);
        }
        if (t.cites.len != 0) {
            try buf.appendSlice(self.gpa, ",\"cites\":[");
            for (t.cites, 0..) |c, i| {
                if (i != 0) try buf.append(self.gpa, ',');
                try codec.writeJsonString(buf, self.gpa, c);
            }
            try buf.append(self.gpa, ']');
        }
        try buf.appendSlice(self.gpa, ",\"src\":");
        try codec.writeJsonString(buf, self.gpa, t.src.token());
        try buf.print(self.gpa, ",\"ts\":{d}}}\n", .{t.ts});
    }

    /// Append one body line (`{"id":..,"body":..}`, deterministic key order).
    pub fn emitTombstoneBody(self: *Store, buf: *std.ArrayList(u8), id: Ulid, body: []const u8) !void {
        try buf.appendSlice(self.gpa, body_line_open);
        try buf.appendSlice(self.gpa, &id.text);
        try buf.appendSlice(self.gpa, "\",\"body\":");
        try codec.writeJsonString(buf, self.gpa, body);
        try buf.appendSlice(self.gpa, "}\n");
    }

    pub const BodyRow = struct { id: Ulid, body: []const u8 };

    /// Append `rows` to `.tracker/tombstone-bodies.jsonl` (read-modify-
    /// atomicWrite, like `appendTombstones`). Empty bodies are skipped: no line
    /// and "no body" read the same, and the file stays smaller.
    pub fn appendTombstoneBodies(self: *Store, sub: Io.Dir, rows: []const BodyRow) !usize {
        var n: usize = 0;
        for (rows) |r| {
            if (r.body.len != 0) n += 1;
        }
        if (n == 0) return 0;
        var lk = try self.lockTombstones(sub);
        defer if (lk) |*f| f.close(self.io);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try self.seedAppend(sub, tombstone_bodies_name, &out);
        for (rows) |r| {
            if (r.body.len == 0) continue;
            try self.emitTombstoneBody(&out, r.id, r.body);
        }
        try self.atomicWrite(sub, tombstone_bodies_name, out.items);
        return n;
    }

    /// The id a `tombstone-bodies.jsonl` line is keyed by: its leading
    /// `{"id":"<26>"` as `emitTombstoneBody` writes it, canonicalized through
    /// `ulid.parse`. The ONE id-matching predicate for every body reader
    /// (`show` and `list` agree on which lines belong to an id), and the cheap
    /// skip for every other line: no JSON decode unless the id is wanted.
    fn bodyLineId(raw: []const u8) ?Ulid {
        const line = std.mem.trim(u8, raw, " \t\r");
        const prefix = body_line_open;
        if (line.len < prefix.len + ulid.len or !std.mem.startsWith(u8, line, prefix)) return null;
        return ulid.parse(line[prefix.len..][0..ulid.len]) catch null;
    }

    /// The body of one already-id-matched line, or null for a garbled line (a
    /// garbled line must not hide a good one). Caller-owned.
    fn decodeBodyLine(gpa: std.mem.Allocator, raw: []const u8) !?[]u8 {
        const line = std.mem.trim(u8, raw, " \t\r");
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch return null;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const body = switch (root.get("body") orelse return null) {
            .string => |x| x,
            else => return null,
        };
        return try gpa.dupe(u8, body);
    }

    /// Final bodies of the `wanted` compacted ids in ONE pass over the file (one
    /// read, counted once), keyed by id text; only wanted ids are decoded or
    /// stored, and the last matching line wins. The single reader behind
    /// `lookupTombstoneBody` (`show`) and `list`'s body search. Never called on
    /// the load path (01M3YMBZP). Caller frees with `freeTombstoneBodies`.
    pub fn tombstoneBodies(self: *Store, gpa: std.mem.Allocator, wanted: []const Ulid) !std.AutoHashMapUnmanaged([ulid.len]u8, []u8) {
        if (builtin.is_test) self.bodies_file_reads += 1;
        var map: std.AutoHashMapUnmanaged([ulid.len]u8, []u8) = .empty;
        errdefer freeTombstoneBodies(gpa, &map);
        var sub = self.dir.openDir(self.io, tracker_subdir, .{}) catch return map;
        defer sub.close(self.io);
        const bytes = sub.readFileAlloc(self.io, tombstone_bodies_name, gpa, .unlimited) catch return map;
        defer gpa.free(bytes);
        var want: std.AutoHashMapUnmanaged([ulid.len]u8, void) = .empty;
        defer want.deinit(gpa);
        for (wanted) |w| try want.put(gpa, w.text, {});
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |raw| {
            const id = bodyLineId(raw) orelse continue;
            if (!want.contains(id.text)) continue;
            const copy = (try decodeBodyLine(gpa, raw)) orelse continue;
            errdefer gpa.free(copy);
            const gop = try map.getOrPut(gpa, id.text);
            if (gop.found_existing) gpa.free(gop.value_ptr.*);
            gop.value_ptr.* = copy;
        }
        return map;
    }

    /// The stored final body for a compacted id, or null if none is recorded.
    /// Caller-owned. Last matching line wins (same reader as `list`'s search).
    pub fn lookupTombstoneBody(self: *Store, gpa: std.mem.Allocator, id: Ulid) !?[]u8 {
        var map = try self.tombstoneBodies(gpa, &.{id});
        defer freeTombstoneBodies(gpa, &map);
        const kv = map.fetchRemove(id.text) orelse return null;
        return kv.value;
    }

    pub fn freeTombstoneBodies(gpa: std.mem.Allocator, map: *std.AutoHashMapUnmanaged([ulid.len]u8, []u8)) void {
        var vit = map.valueIterator();
        while (vit.next()) |v| gpa.free(v.*);
        map.deinit(gpa);
    }

    /// Ids that already have a body line, for the maintenance verbs
    /// (`--rebuild` skips them, `--verify` reports tombstones missing one).
    /// Reads each line's leading `{"id":"<26>"` as `emitTombstoneBody` writes it
    /// — no JSON decode, so it is cheap on a large file. Caller `deinit`s.
    pub fn tombstoneBodyIds(self: *Store, gpa: std.mem.Allocator) !std.AutoHashMapUnmanaged([ulid.len]u8, void) {
        if (builtin.is_test) self.bodies_file_reads += 1;
        var set: std.AutoHashMapUnmanaged([ulid.len]u8, void) = .empty;
        errdefer set.deinit(gpa);
        var sub = self.dir.openDir(self.io, tracker_subdir, .{}) catch return set;
        defer sub.close(self.io);
        const bytes = sub.readFileAlloc(self.io, tombstone_bodies_name, gpa, .unlimited) catch return set;
        defer gpa.free(bytes);
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |raw| {
            const id = bodyLineId(raw) orelse continue;
            try set.put(gpa, id.text, {});
        }
        return set;
    }

    /// Append `rows` to `.tracker/tombstones.jsonl`. Returns how many lines were
    /// written. The append is a read-modify-atomicWrite (same shape as
    /// `quarantineGhosts`) so a crash cannot leave a half-line behind.
    ///
    /// An id already in the index is skipped — UNLESS the new row strictly
    /// improves the record (`supersedes`). That exception is what lets a fix to
    /// the reconstruction reach a store that already ran the old one
    /// (01M2V2TYC): `--rebuild` is idempotent by id, so without it the 2521
    /// membership-less records this file's fix exists to repair would stay
    /// membership-less forever, and the fix would only ever help stores that
    /// had never been rebuilt. `loadTombstones` is last-line-wins per id, so an
    /// appended better record simply supersedes the earlier one on the next
    /// fold; nothing is rewritten in place.
    pub const TombstoneWrite = struct {
        /// Ids the index had never heard of.
        new: usize = 0,
        /// Ids already on record whose row this call improved (`supersedes`).
        upgraded: usize = 0,

        pub fn total(w: TombstoneWrite) usize {
            return w.new + w.upgraded;
        }
    };

    pub fn appendTombstones(self: *Store, sub: Io.Dir, rows: []const Tombstone) !TombstoneWrite {
        if (rows.len == 0) return .{};

        // Serialize the whole read-modify-write against every other writer, and
        // judge each row against what is on disk NOW, not the index this Store
        // loaded before it waited for its turn.
        var lk = try self.lockTombstones(sub);
        defer if (lk) |*f| f.close(self.io);
        if (lk != null) try self.loadTombstones();

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try self.seedAppend(sub, tombstones_name, &out);

        var w: TombstoneWrite = .{};
        for (rows) |t| {
            var row = t;
            if (self.tombstone_index.get(key(t.id))) |idx| {
                const old = self.tombstones.items[idx];
                if (supersedes(t, old)) {
                    // `old` is a reconstruction: `t` replaces it wholesale.
                } else if (grantsRuling(t, old)) {
                    // `old` is a `compact` record (authoritative, never
                    // overwritten) that predates the ruling fields: keep it
                    // and graft on only what the history recovered.
                    row = old;
                    // `yes` outranks `no` outranks `unknown`.
                    row.decision = if (old.decision == .yes or t.decision == .yes) .yes else if (old.decision == .no or t.decision == .no) .no else .unknown;
                    // Decide on `old`'s OWN fields: an amend-supplied ruling is
                    // not written into the record and never blocks the
                    // recovered one (the fold prefers own over amend).
                    row.ruled_by_amended = false;
                    if (old.ruled_by_amended) {
                        row.ruled_by = null;
                        row.cites = &.{};
                    }
                    if (row.ruled_by == null) {
                        row.ruled_by = t.ruled_by;
                        row.cites = t.cites;
                    }
                } else continue;
                w.upgraded += 1;
            } else {
                w.new += 1;
            }
            try self.emitTombstone(&out, row);
        }
        if (w.total() == 0) return w;
        try self.atomicWrite(sub, tombstones_name, out.items);
        return w;
    }

    /// Is `new` a strictly better record for this id than `old`? Only two ways,
    /// both of them "a reconstruction is being replaced by something that knows
    /// more":
    ///   * `old` came from `git-history` and `new` from `compact` — the latter
    ///     was written at the moment of collection, from the live store, and is
    ///     authoritative about state, arcs and time;
    ///   * both are reconstructions, and `new` recovered arc memberships that
    ///     `old` has none of (01M2V2TYC — the old scan recovered title and
    ///     end-state but never read the `in` edges).
    /// A `compact`-sourced record is NEVER overwritten by a reconstruction, and
    /// nothing is overwritten merely for being newer: an equal-or-worse row is
    /// dropped, so re-running `--rebuild` stays a no-op once it has nothing to
    /// add.
    fn supersedes(new: Tombstone, old: Tombstone) bool {
        const old_recovered = old.src.is(.@"git-history");
        if (!old_recovered) return false;
        if (new.src.is(.compact)) return true;
        if (old.arcs.len == 0 and new.arcs.len > 0) return true;
        // Third case, added with `raised` (01M2VFW5F) and for the same reason
        // the second one exists: `--rebuild` is idempotent by id, so without it
        // a record written by an earlier reconstruction would stay
        // provenance-less forever and the fix would only ever reach stores that
        // had never been rebuilt. That was the 01M2V2TYC lesson; applying it in
        // advance this time.
        if (old.raised.len == 0 and new.raised.len > 0) return true;
        return grantsRuling(new, old);
    }

    /// Does the reconstruction `new` carry decision/ruling facts `old` lacks
    /// (01M8NRG4R)? Records from before those fields existed are the case this
    /// backfills; it applies to a `compact`-sourced `old` too, where only these
    /// fields are grafted on (see `appendTombstones`).
    fn grantsRuling(new: Tombstone, old: Tombstone) bool {
        if (!new.src.is(.@"git-history")) return false;
        const old_own_by = old.ruled_by != null and !old.ruled_by_amended;
        return (new.isDecision() and !old.isDecision()) or (new.ruled_by != null and !old_own_by) or
            (new.decision != .unknown and old.decision == .unknown);
    }

    /// After the WHOLE fold: every node that never received an `add` is a ghost
    /// (see `ghost_tasks`). Sorted by id so the warning order is stable across
    /// runs — the task map's iteration order is not.
    pub fn collectGhostTasks(self: *Store) !void {
        self.ghost_tasks.clearRetainingCapacity();
        var it = self.tasks.iterator();
        while (it.next()) |entry| {
            if (!entry.value_ptr.has_add) try self.ghost_tasks.append(self.gpa, entry.value_ptr.id);
        }
        std.sort.pdq(Ulid, self.ghost_tasks.items, {}, Ulid.lessThan);
    }

    /// Read `.tracker/config.json` into `self.config`. Best-effort and never
    /// fatal: an absent file (or no `.tracker/` yet) leaves the defaults; a file
    /// present but unparseable sets `config_malformed` and still leaves defaults,
    /// so a broken config can never block a mutating command. Strings are dup'd
    /// into the store arena so they outlive the parse tree.
    pub fn loadConfig(self: *Store) !void {
        // A re-read (`cmdConfig` reloads after writing) must not inherit the
        // previous read's verdict.
        self.config_malformed = false;
        self.config_unreadable = false;
        self.config.views = &.{};
        self.config.views_ignored = &.{};
        var sub = self.dir.openDir(self.io, tracker_subdir, .{}) catch return;
        defer sub.close(self.io);
        const bytes = sub.readFileAlloc(self.io, config_name, self.gpa, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.FileNotFound => return,
            else => {
                self.config_unreadable = true;
                return;
            },
        };
        defer self.gpa.free(bytes);

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, bytes, .{}) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                self.config_malformed = true;
                return;
            },
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => {
                self.config_malformed = true;
                return;
            },
        };
        self.config.render_out = self.readNestedOut(root, "render");
        self.config.render_brief = self.readRenderBrief(root);
        self.config.archive_out = self.readNestedOut(root, "archive");
        self.config.decisions_out = self.readNestedKey(root, "archive", "decisions_out");
        self.config.archive_routes = self.readArchiveRoutes(root);
        self.config.add_arcless_error = self.readAddArclessError(root);
        self.config_stale_require_gate = hasArchiveRequireGate(root);
        self.config.backup_retain = self.readBackupRetain(root);
        self.readViews(root);
    }

    /// Parse `views` into `config.views` / `config.views_ignored`. Every shape
    /// error skips the smallest enclosing unit (a bad `views` skips them all; a
    /// bad entry skips that one view) and names it; none fails the load.
    fn readViews(self: *Store, root: std.json.ObjectMap) void {
        const vv = root.get("views") orelse return;
        var views: std.ArrayList(View) = .empty;
        var bad: std.ArrayList([]const u8) = .empty;
        const vo = switch (vv) {
            .object => |o| o,
            else => {
                const nm = self.a().dupe(u8, "views") catch return;
                bad.append(self.a(), nm) catch return;
                self.config.views_ignored = bad.items;
                return;
            },
        };
        var it = vo.iterator();
        entries: while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            var view: View = .{ .name = self.a().dupe(u8, name) catch return };
            const eo = switch (entry.value_ptr.*) {
                .object => |o| o,
                else => {
                    self.noteBadView(&bad, name);
                    continue :entries;
                },
            };
            var eit = eo.iterator();
            while (eit.next()) |f| {
                const is_tags = std.mem.eql(u8, f.key_ptr.*, "tags");
                if (!is_tags and !std.mem.eql(u8, f.key_ptr.*, "not_tags")) {
                    self.noteBadView(&bad, name); // an unknown key is a typo, not a no-op
                    continue :entries;
                }
                const arr = switch (f.value_ptr.*) {
                    .array => |ar| ar,
                    else => {
                        self.noteBadView(&bad, name);
                        continue :entries;
                    },
                };
                var tags: std.ArrayList([]const u8) = .empty;
                for (arr.items) |item| {
                    const str = switch (item) {
                        .string => |x| x,
                        else => {
                            self.noteBadView(&bad, name);
                            continue :entries;
                        },
                    };
                    if (str.len == 0) {
                        self.noteBadView(&bad, name);
                        continue :entries;
                    }
                    tags.append(self.a(), self.a().dupe(u8, str) catch return) catch return;
                }
                const owned = tags.toOwnedSlice(self.a()) catch return;
                if (is_tags) view.tags = owned else view.not_tags = owned;
            }
            views.append(self.a(), view) catch return;
        }
        std.sort.pdq(View, views.items, {}, struct {
            fn lt(_: void, x: View, y: View) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        self.config.views = views.items;
        self.config.views_ignored = bad.items;
    }

    fn noteBadView(self: *Store, bad: *std.ArrayList([]const u8), name: []const u8) void {
        const path = self.a().print("views.{s}", .{name}) catch return;
        bad.append(self.a(), path) catch {};
    }

    pub fn viewNamed(self: *const Store, name: []const u8) ?View {
        for (self.config.views) |v| if (std.mem.eql(u8, v.name, name)) return v;
        return null;
    }

    /// The config object named `name` under the root, or null when it is
    /// absent or not an object (every reader here treats both as "unset").
    fn configSection(root: std.json.ObjectMap, name: []const u8) ?std.json.ObjectMap {
        const v = root.get(name) orelse return null;
        return switch (v) {
            .object => |o| o,
            else => null,
        };
    }

    /// Pull `compact.backup_retain` (a non-negative integer) from the config
    /// root. Returns `default_backup_retain` for a missing section/key, a
    /// non-integer value, or a negative one — a malformed knob must never
    /// silently disable the pre-compact backup it configures.
    fn readBackupRetain(_: *Store, root: std.json.ObjectMap) usize {
        const so = configSection(root, "compact") orelse return default_backup_retain;
        const rv = so.get("backup_retain") orelse return default_backup_retain;
        const n = switch (rv) {
            .integer => |i| i,
            else => return default_backup_retain,
        };
        if (n < 0) return default_backup_retain;
        return @intCast(n);
    }

    /// Pull `archive.routes` (a JSON object `{ "<tag>": "<path>", ... }`) from
    /// the config root, arena-dup'd. Absent section/key, or a non-object
    /// value, yields an empty slice — the "no extra destinations configured"
    /// default that keeps a single-changelog repo's behavior unchanged. A
    /// non-string value for a given tag is skipped rather than failing the
    /// whole load, matching every other reader here (a broken config entry
    /// never blocks a command; it just doesn't route that one tag).
    fn readArchiveRoutes(self: *Store, root: std.json.ObjectMap) []const ArchiveRoute {
        const so = configSection(root, "archive") orelse return &.{};
        const rv = so.get("routes") orelse return &.{};
        const ro = switch (rv) {
            .object => |o| o,
            else => return &.{},
        };
        var out: std.ArrayList(ArchiveRoute) = .empty;
        var it = ro.iterator();
        while (it.next()) |entry| {
            const path = switch (entry.value_ptr.*) {
                .string => |s| s,
                else => continue,
            };
            const tag_dup = self.a().dupe(u8, entry.key_ptr.*) catch return &.{};
            const path_dup = self.a().dupe(u8, path) catch return &.{};
            out.append(self.a(), .{ .tag = tag_dup, .out = path_dup }) catch return &.{};
        }
        return out.toOwnedSlice(self.a()) catch &.{};
    }

    /// True iff the config still carries the removed `archive.require_gate`
    /// key, whatever its value: it is ignored, and the load warns.
    fn hasArchiveRequireGate(root: std.json.ObjectMap) bool {
        const so = configSection(root, "archive") orelse return false;
        return so.contains("require_gate");
    }

    /// `render.brief` (a boolean). Absent, null or a wrong type is false, like
    /// every other reader here: a broken knob never blocks a command.
    fn readRenderBrief(_: *Store, root: std.json.ObjectMap) bool {
        const so = configSection(root, "render") orelse return false;
        const bv = so.get("brief") orelse return false;
        return switch (bv) {
            .bool => |b| b,
            else => false,
        };
    }

    /// Pull `add.arcless` (a string, `"warn"` or `"error"`) from the config
    /// root. Returns `false` (warn) for a missing section/key, a non-string
    /// value, or any string other than exactly `"error"` — so a typo degrades
    /// to the safe default rather than silently hard-erroring every add.
    fn readAddArclessError(_: *Store, root: std.json.ObjectMap) bool {
        const so = configSection(root, "add") orelse return false;
        const ov = so.get("arcless") orelse return false;
        const s = switch (ov) {
            .string => |str| str,
            else => return false,
        };
        return std.mem.eql(u8, s, "error");
    }

    /// Pull `<section>.out` (a string) from the config root, arena-dup'd. Returns
    /// null when the section, the `out` key, or its string type is absent — a
    /// `null` JSON value or a missing key both mean "unset" (fall back to stdout).
    fn readNestedOut(self: *Store, root: std.json.ObjectMap, section: []const u8) ?[]const u8 {
        return self.readNestedKey(root, section, "out");
    }

    /// `readNestedOut` generalized to any string key inside a section — same
    /// absent/wrong-type-is-unset contract, so a broken entry never blocks a
    /// command.
    fn readNestedKey(self: *Store, root: std.json.ObjectMap, section: []const u8, key_name: []const u8) ?[]const u8 {
        const so = configSection(root, section) orelse return null;
        const ov = so.get(key_name) orelse return null;
        const s = switch (ov) {
            .string => |str| str,
            else => return null,
        };
        return self.a().dupe(u8, s) catch null;
    }

    /// One decoded line, held so the whole file can be ORDERED before any of it
    /// is applied. `idx` is the original file position, which makes the sort a
    /// total order — a ts tie replays in file order, and no stable sort is
    /// needed to get a deterministic fold.
    const Pending = struct {
        ev: Event,
        ts: i64,
        idx: usize,

        fn less(_: void, x: Pending, y: Pending) bool {
            if (x.ts != y.ts) return x.ts < y.ts;
            return x.idx < y.idx;
        }
    };

    /// Read the snapshot and the log for `load`. The log is folded with `reorder`
    /// (by `ts`, ties in file order, byte-identical duplicate lines dropped first)
    /// instead of straight file order.
    ///
    /// The log gets `reorder`; the snapshot does NOT. `log.jsonl` is union-merged
    /// by git (`merge=union`), which concatenates two writers' regions in
    /// whatever order the driver picks — so file order there is not chronological
    /// order, while every event already carries the `ts` that is. Folding in file
    /// order let a merge decide which of two `setTitle`s won, and let a lane's
    /// resurrected pre-compact events land after the state that superseded them
    /// (01M0EJGYH). `snapshot.jsonl` is a whole-file baseline written only by a
    /// serialized `compact` and never union-merged, so its file order IS its
    /// authored order — reordering it would only risk disturbing the canonical
    /// add-before-edges sequence `serializeState` emits.
    ///
    /// The fold no longer depends on the merge driver's line order — the same
    /// set of events lands in the same state every time. An event that a
    /// compact already folded into the snapshot, then resurrected by a stale
    /// lane, is withheld by the task's snapshot watermark (`supersededBy`); a
    /// task whose snapshot entry has no watermark (legacy snapshot) is not
    /// judged.
    ///
    /// Reading is `readSnapshotAndLog`; folding is `foldBytes` with `reorder`.
    fn readSnapshotAndLog(self: *Store, snap_ident: *?FileIdent, log_ident: *?FileIdent, through: ?Io.File) !SnapshotAndLog {
        var sub = self.dir.openDir(self.io, tracker_subdir, .{}) catch |e| switch (e) {
            error.FileNotFound => return .{}, // no store yet -> empty fold
            else => return e,
        };
        defer sub.close(self.io);

        // The log's shared lock first, and held across the snapshot read: a
        // `compact` holds the old log exclusively until it has renamed in
        // both the new snapshot and the new empty log, so a reader that got
        // this lock sees the pair as of before the compact, or (once it
        // notices the path now names another inode and reopens) as of after.
        // Reading the snapshot first would pair an OLD snapshot with the NEW
        // empty log and lose everything since the previous compact.
        // A handle this Store already holds locked (compact's, or the open
        // session's) is read through, never reopened: a second handle's shared
        // lock would wait on our own exclusive one forever.
        const held: ?Io.File = through orelse if (self.session) |s| s.f else null;
        var log_f: ?Io.File = null;
        defer if (log_f) |f| if (held == null) f.close(self.io);
        var locked = true;
        if (held) |f| {
            log_f = f;
        } else {
            var attempts: usize = 0;
            while (true) : (attempts += 1) {
                if (attempts == 8) return error.LogChanged;
                const f = sub.openFile(self.io, log_name, .{ .lock = .none }) catch |e| switch (e) {
                    error.FileNotFound => break,
                    else => return e,
                };
                locked = self.tryLockFile(f, .shared) catch |e| {
                    f.close(self.io);
                    return e;
                };
                if (!locked) self.reads_unlocked = true;
                self.checkHandleIsPath(sub, f) catch |e| {
                    f.close(self.io);
                    if (e == error.LogChanged) continue;
                    return e;
                };
                log_f = f;
                break;
            }
        }

        var out: SnapshotAndLog = .{};
        errdefer if (out.snap) |b| self.gpa.free(b);
        out.snap = self.readIdent(sub, snapshot_name, false, snap_ident) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        if (builtin.is_test) {
            if (self.test_after_snapshot_read) |h| h.run(h.ctx);
        }
        if (log_f) |f| out.log = try self.readOpenIdent(f, locked, log_ident);
        return out;
    }

    /// Account `bytes` as appended to the loaded log prefix.
    fn absorbLog(self: *Store, bytes: []const u8) void {
        if (self.log_head_len < log_window) {
            const n = @min(log_window - self.log_head_len, bytes.len);
            @memcpy(self.log_head[self.log_head_len..][0..n], bytes[0..n]);
            self.log_head_len += n;
        }
        if (bytes.len >= log_window) {
            @memcpy(&self.log_tail, bytes[bytes.len - log_window ..]);
            self.log_tail_len = log_window;
        } else {
            const keep = @min(self.log_tail_len, log_window - bytes.len);
            @memmove(self.log_tail[0..keep], self.log_tail[self.log_tail_len - keep .. self.log_tail_len]);
            @memcpy(self.log_tail[keep..][0..bytes.len], bytes);
            self.log_tail_len = keep + bytes.len;
        }
        self.log_len += bytes.len;
    }

    /// Fold a slice of event lines into the store: the body of `load`'s fold,
    /// split out unchanged. With `reorder` it drops byte-identical lines,
    /// records unknown ops, sorts by `ts` (ties in file order) and skips
    /// watermark-superseded events.
    fn foldBytes(self: *Store, bytes: []const u8, reorder: bool, tail: bool) !void {
        self.defer_edge_removal = true;
        defer {
            self.defer_edge_removal = false;
            self.compactDeadEdges();
        }
        // Held only when reordering; each entry owns codec-dup'd strings until
        // it is applied and freed below.
        var pending: std.ArrayList(Pending) = .empty;
        defer {
            for (pending.items) |p| codec.freeEvent(self.gpa, p.ev);
            pending.deinit(self.gpa);
        }
        // Byte-identical lines seen so far. Keys borrow `bytes`, which outlives
        // this set (freed by the defer above it).
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.gpa);

        var it = std.mem.splitScalar(u8, bytes, '\n');
        var idx: usize = 0;
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            if (reorder) {
                const gop = try seen.getOrPut(self.gpa, trimmed);
                if (gop.found_existing) {
                    // A union-merge resurrection re-concatenates whole regions
                    // of an already-folded log; the copies are byte-identical
                    // (same ts included), so collapsing them is a no-op that
                    // costs nothing and keeps the fold's cost linear in the
                    // DISTINCT event count.
                    self.deduped_log_lines += 1;
                    continue;
                }
                const h = std.hash.Wyhash.hash(0, trimmed);
                const hg = try self.line_hashes.getOrPut(self.gpa, h);
                // A tail line identical to one already folded is dropped, as a
                // fresh load (which keeps the first copy) would. Only on the
                // catch-up path: at load a hit could only be a collision.
                if (tail and hg.found_existing) {
                    self.deduped_log_lines += 1;
                    continue;
                }
            }
            const maybe_ev = codec.decode(self.gpa, trimmed);
            if (maybe_ev) |ev| {
                if (reorder) {
                    pending.append(self.gpa, .{
                        .ev = ev,
                        .ts = model.eventTs(ev),
                        .idx = idx,
                    }) catch |e| {
                        codec.freeEvent(self.gpa, ev);
                        return e;
                    };
                    idx += 1;
                } else {
                    // Free the codec's gpa-dup'd transient strings after apply
                    // re-dups into the arena.
                    defer codec.freeEvent(self.gpa, ev);
                    try self.apply(ev);
                }
            } else |e| {
                // An unrecognized op is skip-and-warn by default, not fatal —
                // see `skipped_unknown_ops`'s doc comment for why. Any OTHER
                // decode failure on this line (bad JSON, a known op missing a
                // required field, ...) is a genuinely corrupt line, not a
                // forward-compat gap, and stays fatal exactly as before.
                if (e != error.UnknownOp) return e;
                if (try self.recordSkippedUnknownOp(trimmed)) continue;
                return e;
            }
        }

        if (reorder) {
            std.sort.pdq(Pending, pending.items, {}, Pending.less);
            for (pending.items) |p| {
                if (self.supersededBy(p.ev)) |id| {
                    try self.noteSuperseded(id);
                    continue;
                }
                try self.apply(p.ev);
            }
        }
    }

    /// Read the whole of `name` under a SHARED advisory lock — the reader half
    /// of `persistAppend`'s exclusive one (01M32AHNQ). Without it a reader can
    /// land between a writer's length and pwrite and see a half-written last
    /// line; measured mid-wave as one `list` failing `NotAnObject` while the
    /// `show` right after it on the same tree loaded fine. Readers never block
    /// each other, and the handle is closed before any append this process
    /// makes, so a verb never waits on its own lock.
    fn readLocked(self: *Store, sub: Io.Dir, name: []const u8) ![]u8 {
        var ident: ?FileIdent = null;
        return self.readIdent(sub, name, true, &ident);
    }

    /// Read the whole of `name`, under a shared lock when `shared`, and record
    /// the identity of the very handle it was read through (size is what was
    /// actually read), so the catch-up compares against exactly this file.
    fn readIdent(self: *Store, sub: Io.Dir, name: []const u8, shared: bool, ident: *?FileIdent) ![]u8 {
        const held: ?Io.File = if (self.session) |s| s.f else null;
        if (shared and held != null and std.mem.eql(u8, name, log_name)) {
            const f = held.?;
            const buf = try self.readHandleAll(f);
            var id = FileIdent.of(try f.stat(self.io));
            id.size = buf.len;
            ident.* = id;
            return buf;
        }
        var f = try sub.openFile(self.io, name, .{ .lock = .none });
        defer f.close(self.io);
        // Unlocked fallback (a filesystem with no file locks): an append may
        // be in flight, so the unterminated tail is dropped below.
        const locked = !shared or try self.tryLockFile(f, .shared);
        if (!locked) self.reads_unlocked = true;
        return self.readOpenIdent(f, locked, ident);
    }

    /// `readIdent`'s read half, for a handle already opened (and locked when
    /// `locked`).
    fn readOpenIdent(self: *Store, f: Io.File, locked: bool, ident: *?FileIdent) ![]u8 {
        const st = try f.stat(self.io);
        const buf = try self.gpa.alloc(u8, @intCast(st.size));
        errdefer self.gpa.free(buf);
        const n = try f.readPositionalAll(self.io, buf, 0);
        // An unlocked read keeps whole lines only; the identity records what
        // was folded, so a later catch-up re-reads the tail once complete.
        const keep = if (locked) n else if (std.mem.findScalarLast(u8, buf[0..n], '\n')) |i| i + 1 else 0;
        var id = FileIdent.of(st);
        id.size = keep;
        ident.* = id;
        if (keep == buf.len) return buf;
        // Shorter than its length: truncated underneath us (a `compact`
        // rename or a git checkout, neither of which takes the lock), or a
        // dropped torn tail.
        return self.gpa.realloc(buf, keep);
    }

    /// The snapshot and the log, read together under the log's shared lock by
    /// the same protocol `load` folds (null for an absent file), for readers
    /// that scan raw event lines. Caller frees both with `self.gpa`.
    pub fn readStoreBytes(self: *Store) !SnapshotAndLog {
        var si: ?FileIdent = null;
        var li: ?FileIdent = null;
        return self.readSnapshotAndLog(&si, &li, null);
    }

    /// Every byte of an open file, read through that handle.
    fn readHandleAll(self: *Store, f: Io.File) ![]u8 {
        const st = try f.stat(self.io);
        const buf = try self.gpa.alloc(u8, @intCast(st.size));
        errdefer self.gpa.free(buf);
        const n = try f.readPositionalAll(self.io, buf, 0);
        if (n == buf.len) return buf;
        return self.gpa.realloc(buf, n);
    }

    /// Identity of `name` in `sub` by path, null when absent.
    fn statIdent(self: *Store, sub: Io.Dir, name: []const u8) !?FileIdent {
        const st = sub.statFile(self.io, name, .{}) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        return FileIdent.of(st);
    }

    /// Every body append a later whole-body `setBody` silently discarded
    /// (01M32AHNQ), and whose text is not in the live body today.
    ///
    /// The retroactive half of that fix. `appendBody` stops NEW clobbers, but
    /// every `--append-body` written before it landed as a `setBody` of
    /// base+text, and two of those forked from one base in separate worktrees
    /// leave the later-folded one's body missing the other's text. The events
    /// are all still in the log; only the fold lost them — so replaying each
    /// task's body writes in fold order (snapshot, then the log deduped and
    /// ts-sorted, watermark-withheld events skipped, exactly as `load`)
    /// finds them mechanically:
    ///
    ///   a `setBody` S whose previous body P is NOT a prefix of it, but which
    ///   extends an earlier non-empty body B that P also extends, discarded
    ///   P's text after B.
    ///
    /// B is the longest such earlier body — the fork point. Prefixes compare
    /// with trailing newlines trimmed, the way `appendedBody` joins. An EMPTY
    /// base is never a fork point: onto an empty body a clobbering append and a
    /// deliberate `--replace-body` are the same bytes. The converse limit is
    /// real too: a `--replace-body` that deliberately kept an older body as its
    /// prefix and dropped the text after it matches — the report is "this text
    /// left the body", and whether that was meant is the reader's call. Text
    /// that is back in the live body (re-appended by hand, or carried by a
    /// later write) is not reported. History folded into `snapshot.jsonl` by a
    /// `compact` is beyond reach: the snapshot keeps the result, not the writes.
    pub fn findLostAppends(self: *Store, gpa: std.mem.Allocator) ![]LostAppend {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var evs: std.ArrayList(Pending) = .empty;
        var sub = self.dir.openDir(self.io, tracker_subdir, .{}) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        defer sub.close(self.io);
        var idx: usize = 0;
        for ([_][]const u8{ snapshot_name, log_name }) |name| {
            const is_log = std.mem.eql(u8, name, log_name);
            const bytes = (if (is_log)
                self.readLocked(sub, name)
            else
                sub.readFileAlloc(self.io, name, gpa, .unlimited)) catch |e| switch (e) {
                error.FileNotFound => continue,
                else => return e,
            };
            defer gpa.free(bytes);
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var it = std.mem.splitScalar(u8, bytes, '\n');
            const first = evs.items.len;
            while (it.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                if (is_log and (try seen.getOrPut(arena, trimmed)).found_existing) continue;
                // Unknown ops and malformed lines are `load`'s to report; this
                // diagnostic only reads the body writes it understands.
                const ev = codec.decode(arena, trimmed) catch continue;
                switch (ev) {
                    .add, .setBody, .appendBody => {},
                    else => continue,
                }
                if (is_log and self.supersededBy(ev) != null) continue;
                // The snapshot folds in file order, so it keeps ts 0 here and
                // sorts ahead of every log event, in file order.
                try evs.append(arena, .{ .ev = ev, .ts = if (is_log) model.eventTs(ev) else 0, .idx = idx });
                idx += 1;
            }
            if (is_log) std.sort.pdq(Pending, evs.items[first..], {}, Pending.less);
        }

        const Write = struct { body: []const u8, ts: i64 };
        var history: std.AutoHashMapUnmanaged(Key, std.ArrayList(Write)) = .empty;
        var out: std.ArrayList(LostAppend) = .empty;
        errdefer {
            for (out.items) |l| gpa.free(l.text);
            out.deinit(gpa);
        }
        for (evs.items) |p| {
            const id, const new_body: ?[]const u8 = switch (p.ev) {
                .add => |x| .{ x.id, x.body },
                .setBody => |x| .{ x.id, x.body },
                .appendBody => |x| .{ x.id, null },
                else => unreachable,
            };
            const gop = try history.getOrPut(arena, key(id));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            const h = gop.value_ptr;
            const prev: []const u8 = if (h.items.len == 0) "" else h.items[h.items.len - 1].body;
            const body = new_body orelse try appendedBody(arena, prev, p.ev.appendBody.text);
            if (p.ev == .setBody and h.items.len >= 2) clobber: {
                const s_body = p.ev.setBody.body;
                const p_head = std.mem.trimEnd(u8, prev, "\n");
                if (std.mem.startsWith(u8, s_body, p_head)) break :clobber; // an append
                var base: ?[]const u8 = null;
                for (h.items[0 .. h.items.len - 1]) |w| {
                    const b = std.mem.trimEnd(u8, w.body, "\n");
                    if (b.len == 0 or b.len >= p_head.len) continue;
                    if (!std.mem.startsWith(u8, s_body, b) or !std.mem.startsWith(u8, p_head, b)) continue;
                    if (base == null or b.len > base.?.len) base = b;
                }
                const b = base orelse break :clobber;
                const lost = std.mem.trim(u8, p_head[b.len..], "\n");
                if (lost.len == 0) break :clobber;
                if (self.get(id)) |t| if (std.mem.find(u8, t.body, lost) != null) break :clobber;
                try out.append(gpa, .{
                    .id = id,
                    .lost_ts = h.items[h.items.len - 1].ts,
                    .clobber_ts = p.ts,
                    .text = try gpa.dupe(u8, lost),
                });
            }
            try h.append(arena, .{ .body = body, .ts = p.ts });
        }
        return out.toOwnedSlice(gpa);
    }

    /// Record (or bump the count of) a task whose stale event was withheld.
    fn noteSuperseded(self: *Store, id: Ulid) !void {
        const gop = try self.superseded_idx.getOrPut(self.gpa, key(id));
        if (gop.found_existing) {
            self.superseded.items[gop.value_ptr.*].events += 1;
            return;
        }
        errdefer _ = self.superseded_idx.remove(gop.key_ptr.*);
        gop.value_ptr.* = self.superseded.items.len;
        try self.superseded.append(self.gpa, .{ .id = id, .events = 1 });
    }

    /// End-of-fold sweep for `defer_edge_removal`: drop every list slot whose
    /// pair is no longer in its set/index, keeping live order, and re-point
    /// `ins_index` at the new positions. A removed pair is tombstoned and can
    /// never be re-added, so set membership is exactly liveness.
    fn compactDeadEdges(self: *Store) void {
        if (self.dead_edge_slots == 0) return;
        self.dropGraphIndex();
        self.dead_edge_slots = 0;
        var w: usize = 0;
        for (self.needs.items) |e| {
            if (!self.needs_set.contains(edgeKey(e.from, e.to))) continue;
            self.needs.items[w] = e;
            w += 1;
        }
        self.needs.shrinkRetainingCapacity(w);
        w = 0;
        for (self.ins.items) |e| {
            const slot = self.ins_index.getPtr(edgeKey(e.task, e.arc)) orelse continue;
            slot.* = w;
            self.ins.items[w] = e;
            w += 1;
        }
        self.ins.shrinkRetainingCapacity(w);
        w = 0;
        for (self.raises_edges.items) |e| {
            if (!self.raises_set.contains(edgeKey(e.task, e.decision))) continue;
            self.raises_edges.items[w] = e;
            w += 1;
        }
        self.raises_edges.shrinkRetainingCapacity(w);
    }

    /// Undo the edge `append` just added to the list, set and index together,
    /// so a refused (cyclic) edge leaves no stale membership behind.
    fn popNeeds(self: *Store) void {
        self.dropGraphIndex();
        const e = self.needs.pop().?;
        _ = self.needs_set.remove(edgeKey(e.from, e.to));
    }

    fn popIns(self: *Store) void {
        self.dropGraphIndex();
        const e = self.ins.pop().?;
        _ = self.ins_index.remove(edgeKey(e.task, e.arc));
    }

    /// Case-insensitive prefix test that treats Crockford aliases (I/L as 1, O
    /// as 0) as equal, as `ulid.parse` does: an id parsed from alias-bearing
    /// text is stored canonical while a short minted from the typed text keeps
    /// the alias.
    fn isIdPrefix(s: []const u8, id: Ulid) bool {
        for (s, id.text[0..s.len]) |x, y| {
            if (crockfordCanon(x) != crockfordCanon(y)) return false;
        }
        return true;
    }

    fn crockfordCanon(c: u8) u8 {
        return switch (std.ascii.toUpper(c)) {
            'I', 'L' => '1',
            'O' => '0',
            else => |u| u,
        };
    }

    /// `s` dup'd into the arena if it is a usable frozen short for `id`: 1..ulid.len
    /// bytes and a case-insensitive prefix of the id. Otherwise null, with the
    /// refusal recorded in `bad_shorts` so the load warns (never fatal: the
    /// computed short stands in).
    fn checkedShort(self: *Store, id: Ulid, s: []const u8) !?[]const u8 {
        if (s.len >= 1 and s.len <= ulid.len and isIdPrefix(s, id))
            return try self.a().dupe(u8, s);
        try self.bad_shorts.append(self.gpa, .{ .id = id, .short = try self.a().dupe(u8, s) });
        return null;
    }

    /// Handles one line whose `op` is unrecognized (`codec.decode` returned
    /// `error.UnknownOp` on it). Peeks the raw line for the op name + the
    /// `"breaking"` escape hatch (`codec.peekUnknownOp`): if the writer
    /// marked it breaking, returns `false` so the caller propagates the
    /// fatal error unchanged; otherwise records it into
    /// `skipped_unknown_ops` (for main.zig to warn about) and returns `true`
    /// so the caller skips the line and keeps loading. If the line somehow
    /// doesn't even peek cleanly (shouldn't happen for a line `decode` got as
    /// far as `UnknownOp` on), errs toward safety and treats it as breaking.
    fn recordSkippedUnknownOp(self: *Store, line: []const u8) !bool {
        const info = (try codec.peekUnknownOp(self.gpa, line)) orelse return false;
        defer self.gpa.free(info.op);
        if (info.breaking) return false;
        try self.skipped_unknown_ops.append(self.gpa, .{ .op = try self.a().dupe(u8, info.op) });
        return true;
    }

    // ----------------------------------------------------------------- acyclic

    const Color = enum { white, gray, black };

    /// DFS three-color cycle detection over the `needs` edges. `from needs to`
    /// is a directed edge from -> to; a back-edge (to a gray node) is a cycle.
    pub fn checkAcyclic(self: *Store) Error!void {
        var color = std.AutoHashMapUnmanaged(Key, Color){};
        defer color.deinit(self.gpa);

        // Build adjacency: from -> [to...].
        var adj = std.AutoHashMapUnmanaged(Key, std.ArrayList(Ulid)){};
        defer {
            var vit = adj.valueIterator();
            while (vit.next()) |list| list.deinit(self.gpa);
            adj.deinit(self.gpa);
        }
        for (self.needs.items) |e| {
            const gop = try adj.getOrPut(self.gpa, key(e.from));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.gpa, e.to);
        }

        // Iterative DFS (explicit stack) over every task to catch disjoint cycles.
        var task_it = self.tasks.keyIterator();
        while (task_it.next()) |k| {
            if ((color.get(k.*) orelse .white) != .white) continue;
            try self.dfsVisit(k.*, &adj, &color);
        }
    }

    /// True iff `target` is reachable from `start` via the COMBINED self-wait
    /// graph: `needs` edges (from -> to) union `in` membership edges
    /// reversed (arc -> task, since an arc structurally depends on
    /// completing every direct member before IT can be considered done —
    /// see `append`'s doc comment and design.md "Arc-as-prereq"). Pure
    /// query over whatever is currently applied; no allocation escapes.
    ///
    /// This is the incremental, single-edge gate `append` uses: adding a new
    /// directed edge X -> Y closes a cycle iff Y can already reach X, so the
    /// call site checks `combinedReaches(Y, X)` AFTER tentatively applying
    /// the edge — the edge itself points the wrong way to matter to this
    /// search (it goes OUT of X, this search is looking for a path INTO X),
    /// so including it in the graph already is harmless.
    fn combinedReaches(self: *Store, alloc: std.mem.Allocator, start: Ulid, target: Ulid) Error!bool {
        var seen = std.AutoHashMapUnmanaged(Key, void){};
        defer seen.deinit(alloc);
        var stack: std.ArrayList(Ulid) = .empty;
        defer stack.deinit(alloc);
        try stack.append(alloc, start);
        try seen.put(alloc, key(start), {});

        while (stack.pop()) |cur| {
            if (cur.eql(target)) return true;
            for (self.needs.items) |e| {
                if (!e.from.eql(cur)) continue;
                const gop = try seen.getOrPut(alloc, key(e.to));
                if (!gop.found_existing) try stack.append(alloc, e.to);
            }
            for (self.ins.items) |e| {
                if (!e.arc.eql(cur)) continue; // arc -> task, reversed
                const gop = try seen.getOrPut(alloc, key(e.task));
                if (!gop.found_existing) try stack.append(alloc, e.task);
            }
        }
        return false;
    }

    /// Full scan of the COMBINED self-wait graph (see `combinedReaches` for
    /// the edge-set definition) for EVERY cycle anywhere in it — appends the
    /// (from, to) endpoints of the back-edge that closes each one found to
    /// `out` (scan order, not necessarily insertion order; `out` is left
    /// empty, not cleared, on an acyclic graph). Pure query: never mutates
    /// self, never raises on a found cycle — the caller decides what a
    /// cycle means (`append` rejects via `combinedReaches`, `load` warns via
    /// this, once per pair).
    ///
    /// Reports ALL cycles, not just the first: a log can carry more than one
    /// independent self-wait pair (two unrelated bad merges, or debris from
    /// before this check existed), and stopping at the first would leave
    /// every OTHER cycled task exactly as silently unreachable from every
    /// view as the bug this whole mechanism exists to make visible.
    ///
    /// Unlike `combinedReaches` (a single-edge, incremental check), this is
    /// an unconditional full rescan — too expensive to run on every write,
    /// but exactly right for the ONE-TIME check right after `load`, where
    /// the log may hold structure no incremental gate ever validated (a
    /// hand-edited log, a log predating this check, or a union-merge of two
    /// worktree logs — see `load`'s doc comment for why append-time
    /// checking alone cannot catch the merge case).
    pub fn findSelfWaitCycles(self: *Store, out: *std.ArrayList(SelfWaitPair)) Error!void {
        var adj = std.AutoHashMapUnmanaged(Key, std.ArrayList(Ulid)){};
        defer {
            var vit = adj.valueIterator();
            while (vit.next()) |list| list.deinit(self.gpa);
            adj.deinit(self.gpa);
        }
        for (self.needs.items) |e| {
            const gop = try adj.getOrPut(self.gpa, key(e.from));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.gpa, e.to);
        }
        for (self.ins.items) |e| {
            // Reversed: the arc depends on the member, exactly like a needs edge.
            const gop = try adj.getOrPut(self.gpa, key(e.arc));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.gpa, e.task);
        }

        var color = std.AutoHashMapUnmanaged(Key, Color){};
        defer color.deinit(self.gpa);
        var task_it = self.tasks.keyIterator();
        while (task_it.next()) |k| {
            if ((color.get(k.*) orelse .white) != .white) continue;
            try self.selfWaitDfs(k.*, &adj, &color, out);
        }
    }

    fn selfWaitDfs(
        self: *Store,
        start: Key,
        adj: *std.AutoHashMapUnmanaged(Key, std.ArrayList(Ulid)),
        color: *std.AutoHashMapUnmanaged(Key, Color),
        out: *std.ArrayList(SelfWaitPair),
    ) Error!void {
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.gpa);
        try stack.append(self.gpa, .{ .node = start, .idx = 0 });
        try color.put(self.gpa, start, .gray);

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const neighbors: []const Ulid = if (adj.get(top.node)) |list| list.items else &.{};
            if (top.idx < neighbors.len) {
                const next_id = neighbors[top.idx];
                top.idx += 1;
                const nk = key(next_id);
                switch (color.get(nk) orelse .white) {
                    .white => {
                        try color.put(self.gpa, nk, .gray);
                        try stack.append(self.gpa, .{ .node = nk, .idx = 0 });
                    },
                    // A back-edge closes a cycle: RECORD it and keep scanning
                    // (do not push/descend into an already-gray node — that
                    // would loop forever) so a second, independent cycle
                    // elsewhere in the graph is not left unreported.
                    .gray => try out.append(self.gpa, .{ .from = .{ .text = top.node }, .to = next_id }),
                    .black => {},
                }
            } else {
                try color.put(self.gpa, top.node, .black);
                _ = stack.pop();
            }
        }
    }

    const Frame = struct { node: Key, idx: usize };

    fn dfsVisit(
        self: *Store,
        start: Key,
        adj: *std.AutoHashMapUnmanaged(Key, std.ArrayList(Ulid)),
        color: *std.AutoHashMapUnmanaged(Key, Color),
    ) Error!void {
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.gpa);
        try stack.append(self.gpa, .{ .node = start, .idx = 0 });
        try color.put(self.gpa, start, .gray);

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const neighbors: []const Ulid = if (adj.get(top.node)) |list| list.items else &.{};
            if (top.idx < neighbors.len) {
                const next_id = neighbors[top.idx];
                top.idx += 1;
                const nk = key(next_id);
                switch (color.get(nk) orelse .white) {
                    .white => {
                        try color.put(self.gpa, nk, .gray);
                        try stack.append(self.gpa, .{ .node = nk, .idx = 0 });
                    },
                    .gray => return error.DependencyCycle, // back-edge
                    .black => {},
                }
            } else {
                try color.put(self.gpa, top.node, .black);
                _ = stack.pop();
            }
        }
    }

    // ----------------------------------------------------------------- writes

    /// What a caller of the write path may ask it to waive.
    pub const WriteOpts = struct {
        /// Admit a claim on a member of an arc another holder holds
        /// (`trk state --despite-hold`).
        despite_hold: bool = false,
    };

    /// The write-time refusals for a `setState` (lease rules, held arcs,
    /// decisions are not work). Shared by `append` and `appendSetStates` so a
    /// batch is judged by exactly the rules a single write is. Checked at WRITE
    /// time only: the fold applies whatever sequence a merge delivers.
    pub fn checkSetState(self: *Store, id: Ulid, state: State, holder: ?[]const u8, opts: WriteOpts) !void {
        // A lease is taken only on open work.
        if (state == .claimed) {
            if (holder == null or holder.?.len == 0) return error.HolderRequired;
            if (self.tasks.get(key(id))) |t| {
                if (State.claimRefusal(t.state) != null) return error.ClaimRequiresOpen;
            }
        }
        // A decision is a question, not work: it cannot be leased or
        // reported as built. Without this an agent claims a fork and
        // `stale`/`release` start doing lease bookkeeping on it.
        if ((state == .claimed or state == .submitted) and self.isDecision(id))
            return error.DecisionNotWork;
        if (state == .claimed and !opts.despite_hold and try self.heldAgainst(id, holder.?))
            return error.ArcHeld;
    }

    /// Why `holder` may not claim `id` now, or null: the task's own state first,
    /// then a held arc. The reason behind `checkSetState`'s `ClaimRequiresOpen`
    /// and `ArcHeld`.
    pub fn claimRefusalFor(self: *Store, id: Ulid, holder: []const u8) !?State.ClaimRefusal {
        if (self.tasks.get(key(id))) |t| if (State.claimRefusal(t.state)) |r| return r;
        return if (try self.heldAgainst(id, holder)) .arc_held else null;
    }

    /// Is `id` in an arc held by someone else, with `holder` holding none of its
    /// arcs? Never for an arc root: claiming one takes that arc's own hold.
    fn heldAgainst(self: *Store, id: Ulid, holder: []const u8) !bool {
        if (self.isArc(id)) return false;
        const held = try self.heldArcsOf(self.gpa, id, &.{});
        defer self.gpa.free(held);
        for (held) |arc| if (std.mem.eql(u8, self.arcHolder(arc).?, holder)) return false;
        return held.len != 0;
    }

    pub const StateChange = struct { id: Ulid, state: State, holder: ?[]const u8 = null };

    /// Apply several `setState` events as ONE write: every change is checked
    /// (`checkSetState`) against the loaded state before anything is written,
    /// and the clean batch goes out as one length-then-pwrite under one
    /// exclusive lock, rolled back to the old length if the write fails. A
    /// refusal or an I/O error leaves the log as it was, and concurrent
    /// writers cannot interleave inside the batch. A repeated id is
    /// `error.DuplicateId`: two changes to one task in one batch have no
    /// defined meaning against the state as loaded. The checks run under the
    /// lock, after the catch-up (`lockLog`, or the session's `beginWrite`) has
    /// folded everything other writers appended since load (01M8NWABF), and
    /// each line is stamped under it with its key's floor (`stampTs`).
    pub fn appendSetStates(self: *Store, changes: []const StateChange, opts: WriteOpts) !void {
        for (changes, 0..) |c, i| {
            for (changes[0..i]) |p| if (p.id.eql(c.id)) return error.DuplicateId;
        }
        if (changes.len == 0) return;

        const evs = try self.gpa.alloc(Event, changes.len);
        defer self.gpa.free(evs);
        for (changes, evs) |c, *ev| ev.* = .{ .setState = .{ .id = c.id, .state = c.state, .holder = c.holder } };
        try self.appendBatchWith(evs, opts);
    }

    /// The open, exclusively locked log plus the length it had once this Store
    /// was caught up to it. `lockLog` builds it, `writeLocked` writes through it.
    const LogLock = struct {
        sub: Io.Dir,
        f: Io.File,
        len: u64,

        fn close(self: *LogLock, io: Io) void {
            self.f.close(io);
            self.sub.close(io);
        }
    };

    /// The lock a write goes through: the open session's, already caught up
    /// and held until `endWrite`, or a fresh one-shot (caught up here) that the
    /// caller closes into `local`.
    fn acquire(self: *Store, local: *LogLock) !*LogLock {
        if (self.session) |*s| return s;
        local.* = try self.lockLog();
        return local;
    }

    /// Open a WRITE SESSION: take the log's exclusive lock once, catch up
    /// (`catchUp`, so a stale Store is refused with `LogChanged` before the
    /// caller has done anything), and keep the lock until the matching
    /// `endWrite`. Every `append`/`appendSetStates` in between writes under
    /// that held lock with no further catch-up, so a verb that makes several
    /// writes is judged against one consistent state and either starts or
    /// refuses before its first side effect (01M8NWABF). Nests (counted).
    /// Reads (`load`, `readStoreBytes`, `findLostAppends`) inside a session go
    /// through the session's own handle, never a second one that would wait on
    /// this exclusive lock forever. `compact` loads a second Store and takes the
    /// lock itself, so inside a session it is refused (`error.SessionOpen`).
    pub fn beginWrite(self: *Store) !void {
        if (self.session_depth == 0) self.session = try self.lockLog();
        self.session_depth += 1;
    }

    pub fn endWrite(self: *Store) void {
        if (self.session_depth == 0) return;
        self.session_depth -= 1;
        if (self.session_depth == 0) {
            self.session.?.close(self.io);
            self.session = null;
        }
    }

    /// Hash keys for the per-key ts table (`key_ts`): an `in` pair, a doc id.
    fn pairKey(task: Ulid, arc: Ulid) u64 {
        var b: [2 * ulid.len]u8 = undefined;
        @memcpy(b[0..ulid.len], &key(task));
        @memcpy(b[ulid.len..], &key(arc));
        return std.hash.Wyhash.hash(0, &b);
    }

    fn docKey(doc_id: []const u8) u64 {
        return std.hash.Wyhash.hash(1, doc_id);
    }

    fn noteKey(self: *Store, k: u64, ts: i64) !void {
        const gop = try self.key_ts.getOrPut(self.gpa, k);
        if (!gop.found_existing or ts > gop.value_ptr.*) gop.value_ptr.* = ts;
    }

    /// The newest ts already folded for the key(s) `ev` touches, 0 for an op
    /// with no key. Task keys read `Task.last_ts` (plus, for a floor, the
    /// snapshot watermark); `in` is keyed by its (task, arc) pair — its `seq`
    /// is last-write-wins on that pair — and `setDocPath` by its doc id.
    /// dep/undep/unin/raises/unraises commute (tombstone beats add, sets add),
    /// so they are unkeyed. Both the catch-up's older-line refusal and the
    /// stamping floor use this, so they cannot disagree.
    fn keyNewest(self: *Store, ev: Event, with_watermark: bool) i64 {
        switch (ev) {
            .dep, .undep, .unin, .raises, .unraises => return 0,
            .in => |x| return self.key_ts.get(pairKey(x.task, x.arc)) orelse 0,
            .setDocPath => |x| return self.key_ts.get(docKey(x.doc_id)) orelse 0,
            else => {},
        }
        var m: i64 = 0;
        for (model.eventTaskIds(ev)) |maybe| {
            const id = maybe orelse continue;
            const t = self.tasks.get(key(id)) orelse continue;
            m = @max(m, t.last_ts);
            if (with_watermark) m = @max(m, t.watermark);
        }
        return m;
    }

    /// The ts a new event is stamped with, UNDER the log lock: `max(now, newest
    /// ts already folded for its key)` (`keyNewest`). Per key, never global: a
    /// global floor ratchets, since one future-stamped event anywhere would
    /// push every later write into its future. With it, the lines written for
    /// one key sit in file order = ts order, which is what a fresh load's ts
    /// sort reconstructs for that key (01M8NWABF).
    fn stampTs(self: *Store, ev: *Event) i64 {
        const wall = if (builtin.is_test) self.test_clock_ms orelse std.Io.Timestamp.now(self.io, .real).toMilliseconds() else std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        const ts = @max(wall, self.keyNewest(ev.*, true));
        switch (ev.*) {
            inline else => |*x| x.ts = ts,
        }
        return ts;
    }

    /// Open the log under its exclusive lock (see the 01M2V2NPA note in
    /// `lockLogFile`) and catch this Store up with whatever other writers
    /// appended since it loaded, so the checks that follow judge the state a
    /// fresh load would produce. See `catchUp`.
    fn lockLog(self: *Store) !LogLock {
        var sub = try self.dir.createDirPathOpen(self.io, tracker_subdir, .{});
        errdefer sub.close(self.io);
        var f = try self.lockLogFile(sub);
        errdefer f.close(self.io);
        try self.checkHandleIsPath(sub, f);
        const len = try self.catchUp(sub, f);
        return .{ .sub = sub, .f = f, .len = len };
    }

    /// The handle we hold must still BE `log.jsonl`: a `compact` (or a git
    /// checkout) that renamed a new file over the path leaves us holding, and
    /// writing into, an unlinked inode, and the write would be silently lost.
    /// Checked once the lock is held (a writer that queued behind a compact
    /// wakes up here) and again before every write in a session. `LogChanged`
    /// if the path now names a different file, or none.
    fn checkHandleIsPath(self: *Store, sub: Io.Dir, f: Io.File) !void {
        const by_path = sub.statFile(self.io, log_name, .{}) catch |e| switch (e) {
            error.FileNotFound => return error.LogChanged,
            else => return e,
        };
        if (by_path.inode != (try f.stat(self.io)).inode) return error.LogChanged;
    }

    /// Bring memory up to the log's current end, holding its exclusive lock
    /// (01M8NWABF). Returns the log's length.
    ///
    /// The identity check comes first, and is by file, not by length: the
    /// snapshot's identity (inode/file index, size, mtime) must be what load
    /// folded (a `compact` renames both files), and the log must be the same
    /// inode, no shorter. An unchanged log (same size AND mtime) is the common
    /// case and reads nothing (two stats). A same-inode log that GREW takes the
    /// tail path: its first and last `log_window` loaded bytes must be intact
    /// (an in-place rewrite that also grew it fails that), the loaded prefix
    /// must end in a newline, and each tail line is judged BEFORE any is
    /// folded: a line byte-identical to an already-folded one is dropped (a
    /// fresh load keeps the first copy), and a line whose ts is below the
    /// newest ts folded for its key (`keyNewest`) would sort into the middle of
    /// that key's history on a fresh load, so the whole catch-up is refused.
    /// Everything refused is `error.LogChanged`; nothing is written. The tail
    /// is then folded through `foldBytes`, the load's own primitive, and when it
    /// carried a dep or in line the whole graph is re-checked (`checkAcyclic`:
    /// a merged lane can close a cycle neither side had) and the ghost and
    /// self-wait lists are recomputed. Never `load()` here: its shared flock on
    /// a second handle would deadlock against our exclusive one, and a full
    /// fold of an 8.5 MB log costs ~0.4 s while every other writer waits.
    ///
    /// What it does NOT see: an in-place edit of the loaded middle that
    /// changes neither the file's inode nor its windows nor (when the size is
    /// equal) its mtime; and a rewrite that also restores the mtime.
    fn catchUp(self: *Store, sub: Io.Dir, f: Io.File) !u64 {
        const st = try f.stat(self.io);
        const len = st.size;
        if (!FileIdent.eql(try self.statIdent(sub, snapshot_name), self.snap_ident)) return error.LogChanged;
        if (self.log_ident) |li| {
            if (st.inode != li.inode or len < li.size) return error.LogChanged;
            if (len == li.size) {
                if (st.mtime.nanoseconds != li.mtime) return error.LogChanged;
                return len;
            }
        }
        // No log at load (or an empty one just created by `lockLog`).
        if (len == self.log_len) {
            self.log_ident = FileIdent.of(st);
            return len;
        }
        if (self.log_len > 0) {
            var w: [log_window]u8 = undefined;
            self.catchup_reads += 1;
            const hn = try f.readPositionalAll(self.io, w[0..self.log_head_len], 0);
            if (hn != self.log_head_len or !std.mem.eql(u8, w[0..hn], self.log_head[0..hn])) return error.LogChanged;
            self.catchup_reads += 1;
            const tn = try f.readPositionalAll(self.io, w[0..self.log_tail_len], self.log_len - self.log_tail_len);
            if (tn != self.log_tail_len or !std.mem.eql(u8, w[0..tn], self.log_tail[0..tn])) return error.LogChanged;
            // A loaded log not ending in a newline would glue the tail's first
            // line onto its last.
            if (self.log_tail[self.log_tail_len - 1] != '\n') return error.LogChanged;
        }
        const tail = try self.gpa.alloc(u8, @intCast(len - self.log_len));
        defer self.gpa.free(tail);
        self.catchup_reads += 1;
        if (try f.readPositionalAll(self.io, tail, self.log_len) != tail.len) return error.LogChanged;

        // Judge every line before folding any, so a refusal leaves memory as it was.
        // The edge lines are kept for the cycle check on a scratch fold below.
        var graph = false;
        var edge_lines: std.ArrayList(u8) = .empty;
        defer edge_lines.deinit(self.gpa);
        var it = std.mem.splitScalar(u8, tail, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const ev = codec.decode(self.gpa, trimmed) catch |e| switch (e) {
                error.UnknownOp => continue, // `foldBytes` records it
                else => return e,
            };
            defer codec.freeEvent(self.gpa, ev);
            if (self.line_hashes.contains(std.hash.Wyhash.hash(0, trimmed))) continue; // dropped by the fold
            if (model.eventTs(ev) < self.keyNewest(ev, false)) return error.LogChanged;
            switch (ev) {
                .dep, .in => graph = true,
                else => {},
            }
            switch (ev) {
                .dep, .undep, .in, .unin => {
                    try edge_lines.appendSlice(self.gpa, trimmed);
                    try edge_lines.append(self.gpa, '\n');
                },
                else => {},
            }
        }
        if (graph) try self.checkTailAcyclic(edge_lines.items);
        try self.foldBytes(tail, true, true);
        self.absorbLog(tail);
        var id = FileIdent.of(st);
        id.size = len;
        self.log_ident = id;
        try self.collectGhostTasks();
        self.self_wait_cycles.clearRetainingCapacity();
        try self.findSelfWaitCycles(&self.self_wait_cycles);
        return len;
    }

    /// Refuse (`DependencyCycle`) a catch-up tail whose edge lines would leave
    /// `needs` cyclic, BEFORE any of the tail is folded: the edge lists,
    /// membership sets and tombstones are copied into a scratch Store, the
    /// tail's edge lines are folded there through `foldBytes` (the same fold a
    /// fresh load runs; edge events are additive or tombstones, never
    /// withheld by the watermark), and the scratch is checked. `self` is not
    /// touched, so a refusal leaves memory and the identity as they were.
    fn checkTailAcyclic(self: *Store, edge_lines: []const u8) !void {
        var scratch = Store.open(self.gpa, self.io, self.dir);
        defer scratch.deinit();
        try scratch.needs.appendSlice(self.gpa, self.needs.items);
        try scratch.ins.appendSlice(self.gpa, self.ins.items);
        scratch.needs_set = try self.needs_set.clone(self.gpa);
        scratch.ins_index = try self.ins_index.clone(self.gpa);
        scratch.dep_tombstones = try self.dep_tombstones.clone(self.gpa);
        scratch.in_tombstones = try self.in_tombstones.clone(self.gpa);
        try scratch.foldBytes(edge_lines, true, false);
        // `checkAcyclic` starts its walk from every known task.
        for (scratch.needs.items) |e| {
            _ = try scratch.ensureNode(e.from);
            _ = try scratch.ensureNode(e.to);
        }
        try scratch.checkAcyclic();
    }

    /// Write `bytes` (newline-terminated lines) at the log's end, which the
    /// catch-up proved is where this Store's view ends, then account them as
    /// loaded: length, windows, identity (restat: our own write moved the mtime),
    /// and the line hashes.
    fn writeLocked(self: *Store, lk: *LogLock, bytes: []const u8) !void {
        try self.checkHandleIsPath(lk.sub, lk.f);
        // A failed write is cut back to `lk.len` (`writeTail`), which still
        // moved the mtime: re-record the identity so the next write does not
        // read our own rollback as someone else's rewrite.
        errdefer if (lk.f.stat(self.io)) |st| {
            var id = FileIdent.of(st);
            id.size = lk.len;
            self.log_ident = id;
        } else |_| {};
        try self.writeTail(lk.f, lk.len, bytes);
        self.absorbLog(bytes);
        lk.len += bytes.len;
        var id = FileIdent.of(try lk.f.stat(self.io));
        id.size = lk.len;
        self.log_ident = id;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |l| {
            if (l.len != 0) try self.line_hashes.put(self.gpa, std.hash.Wyhash.hash(0, l), {});
        }
    }

    /// Forget what was loaded of the log and take `bytes` as its content, and
    /// re-record both files' identity (after `compact` renamed them).
    fn setLoadedLog(self: *Store, sub: Io.Dir, bytes: []const u8) !void {
        if (builtin.is_test) try self.testFault("setLoadedLog");
        self.log_len = 0;
        self.log_head_len = 0;
        self.log_tail_len = 0;
        self.absorbLog(bytes);
        self.log_ident = try self.statIdent(sub, log_name);
        self.snap_ident = try self.statIdent(sub, snapshot_name);
    }

    fn openLogLocked(self: *Store, sub: Io.Dir) !Io.File {
        const f = try sub.createFile(self.io, log_name, .{
            .read = true,
            .truncate = false,
            .lock = .none,
        });
        errdefer f.close(self.io);
        try self.lockExclusive(f);
        return f;
    }

    /// pwrite `bytes` at `end` and sync. On failure the file is cut back to
    /// `end` (still under the caller's lock), so a short write cannot leave a
    /// torn line for the next load to trip on.
    fn writeTail(self: *Store, f: Io.File, end: u64, bytes: []const u8) !void {
        errdefer f.setLength(self.io, end) catch {};
        if (builtin.is_test) {
            self.tail_writes += 1;
            if (self.fault_after_bytes) |k| {
                self.fault_after_bytes = null;
                try f.writePositionalAll(self.io, bytes[0..@min(k, bytes.len)], end);
                return error.InjectedWriteFault;
            }
        }
        try f.writePositionalAll(self.io, bytes, end);
        try f.sync(self.io);
    }

    /// Append a single event to the log: a batch of one (`appendBatch`).
    pub fn append(self: *Store, ev: Event) !void {
        try self.appendBatch(&.{ev});
    }

    /// An arc/decision declaration pending inside one `appendBatch`, so a later
    /// event of the same batch is judged against it.
    const PendingNature = struct { id: Ulid, arc: bool, on: bool };

    /// Append `events_in` as ONE write: every event is judged and the whole
    /// batch is cycle-checked before any byte reaches the log, the lines go
    /// out as one length-then-pwrite under the log lock, and memory takes the
    /// events only after that write succeeded. A refusal or an I/O error
    /// leaves the log and memory exactly as they were; concurrent writers
    /// cannot interleave inside the batch.
    ///
    /// Judged in order (under the lock, after the catch-up, 01M8NWABF). Only
    /// edges (`dep`/`in`) and arc/decision declarations see the batch's own
    /// earlier events; `checkSetState` and `stampTs` see the state as loaded,
    /// before the batch:
    ///   - `in X`'s `X` must be a declared arc (01KYTFRD7), except literal
    ///     self-membership (`T in T`), which gets the more specific cycle
    ///     refusal below instead;
    ///   - nature conflicts: an arc is a container for work, a decision is a
    ///     question, and a task that is both makes `rule` close an arc root
    ///     with members still open (`DecisionNotArc`, both directions; a
    ///     union merge can still land both, and `next` excludes either way);
    ///   - a `setState` goes through `checkSetState`;
    ///   - a new `dep`/`in` edge must not close a cycle in the COMBINED
    ///     self-wait graph: `needs` edges (from -> to) union `in` edges
    ///     reversed (an arc depends on completing each direct member, see
    ///     design.md "Arc-as-prereq"). Checked incrementally per edge: the
    ///     graph was self-wait-free before it, so any new cycle runs through
    ///     it (`combinedReaches`), which also keeps the check scoped to this
    ///     write when a legacy cycle exists elsewhere. The edges are placed
    ///     tentatively one at a time (`applyEdge`) so a later edge sees an
    ///     earlier one, and undone (`undoEdge`) on any failure.
    ///
    /// Each event is stamped with its key's floor (`stampTs`): a real
    /// wall-clock ts, never below the newest already folded for its key.
    pub fn appendBatch(self: *Store, events_in: []const Event) !void {
        try self.appendBatchWith(events_in, .{});
    }

    /// `appendBatch`, waiving what `opts` names.
    pub fn appendBatchWith(self: *Store, events_in: []const Event, opts: WriteOpts) !void {
        if (events_in.len == 0) return;
        var local: LogLock = undefined;
        const lk = try self.acquire(&local);
        defer if (self.session == null) local.close(self.io);

        const evs = try self.gpa.dupe(Event, events_in);
        defer self.gpa.free(evs);

        const Placed = struct { ev: Event, eff: EdgeEffect };
        var placed: std.ArrayList(Placed) = .empty;
        defer placed.deinit(self.gpa);
        var committed = false;
        defer if (!committed) {
            var i = placed.items.len;
            while (i > 0) {
                i -= 1;
                self.undoEdge(placed.items[i].ev, placed.items[i].eff);
            }
        };
        var pending: std.ArrayList(PendingNature) = .empty;
        defer pending.deinit(self.gpa);

        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(self.gpa);
        self.refused_index = null;
        var judging: ?usize = null;
        errdefer self.refused_index = judging;
        for (evs, 0..) |*ev, ev_idx| {
            judging = ev_idx;
            switch (ev.*) {
                .in => |x| if (!x.task.eql(x.arc) and !self.arcNow(pending.items, x.arc)) return error.UndeclaredArc,
                .arcDeclare => |x| {
                    if (x.declared and self.decisionNow(pending.items, x.id)) return error.DecisionNotArc;
                    try pending.append(self.gpa, .{ .id = x.id, .arc = true, .on = x.declared });
                },
                .decisionDeclare => |x| {
                    if (x.declared and self.arcNow(pending.items, x.id)) return error.DecisionNotArc;
                    try pending.append(self.gpa, .{ .id = x.id, .arc = false, .on = x.declared });
                },
                .setState => |x| try self.checkSetState(x.id, x.state, x.holder, opts),
                else => {},
            }
            _ = self.stampTs(ev);
            switch (ev.*) {
                .dep, .in => {
                    // Reserve the slot BEFORE the edge goes in: an OOM after
                    // `applyEdge` would leave a tentative edge nothing undoes.
                    try placed.ensureUnusedCapacity(self.gpa, 1);
                    const eff = try self.applyEdge(ev.*);
                    placed.appendAssumeCapacity(.{ .ev = ev.*, .eff = eff });
                    if (eff == .added) switch (ev.*) {
                        .dep => |x| if (try self.combinedReaches(self.gpa, x.to, x.from)) return error.DependencyCycle,
                        .in => |x| if (try self.combinedReaches(self.gpa, x.task, x.arc)) return error.DependencyCycle,
                        else => unreachable,
                    };
                },
                else => {},
            }
            try codec.encode(&lines, self.gpa, ev.*);
            try lines.append(self.gpa, '\n');
        }

        judging = null;
        try self.writeLocked(lk, lines.items);
        committed = true;
        for (evs) |ev| try self.apply(ev);
    }

    /// Whether `id` is a declared arc, counting the batch's earlier declarations.
    fn arcNow(self: *Store, pending: []const PendingNature, id: Ulid) bool {
        var i = pending.len;
        while (i > 0) {
            i -= 1;
            if (pending[i].arc and pending[i].id.eql(id)) return pending[i].on;
        }
        return self.isArc(id);
    }

    fn decisionNow(self: *Store, pending: []const PendingNature, id: Ulid) bool {
        var i = pending.len;
        while (i > 0) {
            i -= 1;
            if (!pending[i].arc and pending[i].id.eql(id)) return pending[i].on;
        }
        return self.isDecision(id);
    }

    /// Open (or create) the log under its exclusive lock.
    fn lockLogFile(self: *Store, sub: Io.Dir) !Io.File {
        // Open (or create) the log and write at end-of-file, UNDER AN
        // EXCLUSIVE ADVISORY LOCK on the log itself (01M2V2NPA).
        //
        // length-then-pwrite is a read-modify-write: two writers that both
        // read `end = N` both pwrite at N, and the second overwrites the
        // first — losing an event outright, and, when the two lines differ in
        // length, leaving the survivor with a tail of the loser glued to it
        // (one line holding two JSON objects, which fails the whole load with
        // NotAnObject). Measured: 24 concurrent `trk add` -> 5 lines, 6 of 24
        // titles, store unloadable. The lock closes that window: it is taken
        // at open, before `length`, and released by `close` below, so the
        // whole read-modify-write is serialized against every other trk
        // writer — including ones in sibling worktrees, since the fan-out
        // pattern aims every lane's incidental filings at the MAIN checkout's
        // one log. (merge=union does not help here: it reconciles two
        // committed COPIES of the file, not two processes writing one file in
        // one working tree.)
        //
        // The lock is on the log's own inode, not a sibling lockfile: it is
        // the file being mutated, it needs no new on-disk artifact and no
        // .gitignore entry, and it works unchanged in a store created before
        // this fix. What it deliberately does NOT cover is a whole-file
        // REWRITE of log.jsonl by something that does not take the lock —
        // `compact`'s rename, or a git merge/checkout. Both already carry
        // that hazard explicitly (see `compact`'s doc comment: orchestrator-
        // only, serialized, never while worktrees are in flight); a sibling
        // lockfile would not fix them either, because git does not ask.
        //
        // Blocking, not `lock_nonblocking`: a writer that waits its turn is
        // exactly right here — appends are microseconds — and returning
        // WouldBlock would just move the loss to the caller.
        return self.openLogLocked(sub);
    }

    /// Seed `out` with `name`'s current bytes (none if the file is absent),
    /// newline-terminated, ready for lines to be appended before an
    /// `atomicWrite` of the whole file: the read-modify-write every append-only
    /// side file (`tombstones`, `tombstone-bodies`, `quarantine`) uses.
    fn seedAppend(self: *Store, sub: Io.Dir, name: []const u8, out: *std.ArrayList(u8)) !void {
        const existing = sub.readFileAlloc(self.io, name, self.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer self.gpa.free(existing);
        try out.appendSlice(self.gpa, existing);
        if (out.items.len != 0 and out.items[out.items.len - 1] != '\n')
            try out.append(self.gpa, '\n');
    }

    /// `.{name}.tmp.{16 hex}` in `buf`: the same-directory temp a rewrite of
    /// `name` is staged under (`name` must fit `tmp_name_max`).
    fn tmpNameFor(self: *Store, buf: *[tmp_name_max]u8, name: []const u8) []const u8 {
        var rnd: [8]u8 = undefined;
        self.io.random(&rnd);
        const hex = std.fmt.bytesToHex(rnd, .lower);
        return std.mem.print(buf, ".{s}.tmp.{s}", .{ name, &hex }) catch unreachable;
    }

    /// Atomic full-file write helper: write `data` to a temp file in the same
    /// dir, then rename over `name` (atomic on the same filesystem). Used by
    /// compaction (and any future snapshot rewrite).
    pub fn atomicWrite(self: *Store, sub: Io.Dir, name: []const u8, data: []const u8) !void {
        if (builtin.is_test) try self.testFault(name);
        // Temp name in the SAME dir so the rename is a same-filesystem atomic op.
        // Sized from `name`, so no caller-chosen length can overrun it.
        if (name.len > tmp_name_max - ".".len - ".tmp.".len - 16) return error.NameTooLong;
        var tmp_buf: [tmp_name_max]u8 = undefined;
        const tmp_name = self.tmpNameFor(&tmp_buf, name);
        // A failed write or rename must not leave the temp behind (as `replaceLogLocked`).
        errdefer sub.deleteFile(self.io, tmp_name) catch {};

        {
            var f = try sub.createFile(self.io, tmp_name, .{ .truncate = true });
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, data);
            try f.sync(self.io);
        }
        try sub.rename(tmp_name, sub, name, self.io);
    }

    /// Every task this store would collect right now, as the tombstone rows it
    /// would be entombed as: `isCollectable` (garbage state, or a ghost), its
    /// direct `in` memberships, and the reason it is going. `now` stamps the
    /// rows' collection time — `compact` passes the real clock; a preview
    /// passes `0`, the same "unknown" `Tombstone.ts` a recovered record carries.
    ///
    /// Factored out of `compact` so `compact --dry-run` reports EXACTLY the set
    /// the real run would collect (01M1FMNSZ). A preview computed by a second
    /// implementation would be worth less than none: its whole job is to be
    /// trusted before an irreversible-looking step, and a preview that can
    /// disagree with the run is a preview nobody can act on.
    ///
    /// The returned slice is `alloc`-owned; every string and arc slice inside it
    /// borrows from the store (arena-owned) and dies with it.
    pub fn collectableRows(self: *Store, alloc: std.mem.Allocator, now: i64) ![]Tombstone {
        var rows: std.ArrayList(Tombstone) = .empty;
        errdefer rows.deinit(alloc);
        const all_ids = try self.sortedTaskIds(self.gpa);
        defer self.gpa.free(all_ids);
        for (all_ids) |id| {
            const t = self.tasks.get(key(id)).?;
            if (!isCollectable(t)) continue;
            var arcs: std.ArrayList(Ulid) = .empty;
            for (self.ins.items) |e| {
                if (e.task.eql(id)) try arcs.append(self.a(), e.arc);
            }
            var raised: std.ArrayList(Ulid) = .empty;
            for (self.raises_edges.items) |e| {
                if (e.task.eql(id)) try raised.append(self.a(), e.decision);
            }
            try rows.append(alloc, .{
                .id = id,
                .short = t.short,
                .title = t.title,
                .raised = raised.items,
                .decision = Tombstone.Decision.of(self.isDecision(id)),
                .ruled_by = t.ruled_by,
                .cites = t.cites,
                // A ghost's `open` is `ensureNode`'s default, not a
                // judgment — classify it as what it is, never as its state.
                .reason = if (!t.has_add) .ghost else .{ .state = t.state },
                .arcs = arcs.items,
                .ts = now,
                .src = .compact,
            });
        }
        return rows.toOwnedSlice(alloc);
    }

    /// Compaction result: summary counts for the CLI one-liner.
    pub const CompactResult = struct {
        /// Number of live (non-dropped) tasks written to the new snapshot.
        live_tasks: usize,
        /// Number of events that were in the log before it was truncated.
        log_events_before: usize,
        /// Number of ghost ids GC'd out of this compaction (see `ghost_tasks`).
        ghosts: usize,
        /// Number of raw log lines moved to `quarantine.jsonl` because they
        /// referenced a ghost id.
        quarantined_lines: usize,
        /// Number of tombstone lines appended to `tombstones.jsonl` — one per
        /// task this run physically GC'd that was not already entombed. See
        /// `tombstones_name`.
        tombstoned: usize,
    };

    /// Compact: write a fresh full-state snapshot then truncate the log.
    ///
    /// Takes the log's exclusive lock itself, caught up, from its start until
    /// it returns: another writer's appends are folded in, never truncated
    /// away, and a log that moved under it is refused with `LogChanged`.
    ///
    /// **Crash-safety ordering:**
    ///   1. Serialize state → temp file → rename over snapshot.jsonl  (atomic)
    ///   2. Empty string   → temp file → rename over log.jsonl        (atomic)
    ///
    /// If we crash between step 1 and step 2, the old log is still intact.
    /// Re-folding: new snapshot (current state minus dropped tasks) + old log
    /// (all events including the ones for dropped tasks) → every `apply` is
    /// idempotent (last-write-wins for scalars, dedup-guards for edges), so the
    /// fold converges to the pre-compaction state. Dropped tasks may transiently
    /// reappear; a second compact run cleans them. No data is ever lost.
    ///
    /// **History retention ruling** (resolves docs/design.md open
    /// fork "Compaction & history retention"):
    ///   - `dropped` tasks are EXCLUDED from the snapshot. They are abandoned work
    ///     with no future structural role. Git history preserves the raw log as
    ///     an audit trail if a recovery is ever needed. Dropping them here is the
    ///     GC step: condemn = mark dropped, compact = collect.
    ///   - `done` tasks are KEPT in the snapshot. A completed task is still a live
    ///     structural node: other tasks may hold `needs` edges pointing at it, and
    ///     dropping it from the snapshot would silently un-block their dependents
    ///     on the next load. A done prereq is what makes a dependent eligible —
    ///     losing it corrupts the graph.
    ///   - Edges (`dep`, `in`) involving a dropped endpoint are also excluded.
    ///   - EVERYTHING GC'd IS ENTOMBED FIRST (01M2M2K1J). Excluding a task from
    ///     the snapshot is what makes its id unresolvable, and "never existed"
    ///     and "existed, finished, graduated" then read identically to every
    ///     reader — a wrong "dangling" verdict that invites someone to correct
    ///     a correct citation. So each collected task gets one line in
    ///     `tombstones.jsonl` (id, short, title, why, arcs, when) before any
    ///     rewrite. That does not un-GC anything: the task is still out of the
    ///     graph, out of `next`, out of every view. It is the difference
    ///     between forgetting a task and forgetting that it ever was.
    ///   - GHOST ids are EXCLUDED too, and their log lines are spooled to
    ///     `quarantine.jsonl` first (see `quarantineGhosts`). A ghost is an id
    ///     the fold only ever saw REFERENCED, never `add`ed (`ghost_tasks`) —
    ///     it is not a task, it is the residue of events about one that no
    ///     longer exists. Serializing it would `add` a nameless, arc-less,
    ///     `open` task into the baseline, where it becomes indistinguishable
    ///     from a real one (it now HAS an add, so the load-time ghost warning
    ///     goes quiet forever) and surfaces in `next`/`render` as work. That
    ///     promotion — not the truncation — is the irreversible step, so this
    ///     is a GC class exactly like `dropped`/`archived`, not a refusal.
    ///     (It was a refusal, briefly. The only exit was `--force`, which did
    ///     the promoting; every other suggested remedy was unreachable from
    ///     the CLI — `add` mints a fresh id, so re-filing cannot re-home the
    ///     orphaned events, and nothing but `compact` clears the log lines
    ///     that re-materialize the ghost on every load. A precondition whose
    ///     sole exit is the destructive override is a speed bump, not a
    ///     guard.)
    pub fn compact(self: *Store) !CompactResult {
        // The session already holds the log's exclusive lock; `lockLog` below
        // would wait on it forever.
        if (self.session != null) return error.SessionOpen;
        // The log's exclusive lock for the WHOLE run, caught up first: a writer
        // in a session (or one queued behind us, which `checkHandleIsPath`
        // refuses once it wakes on the renamed-away inode) cannot lose a write
        // into the log this renames, and a lane's appends since this Store
        // loaded refuse the compact (`LogChanged`) instead of being truncated.
        // The new empty log is created locked and renamed into place while the
        // old inode's lock is still held, and stays locked through the verify
        // reload (which reads THROUGH that handle, `loadThrough`: a second
        // handle would deadlock on our own lock, and on Windows, where the lock
        // is mandatory, could not read at all) and any rollback. Every read of
        // the log compact needs goes through a handle it holds, for the same
        // reason.
        var log_lk = try self.lockLog();
        defer log_lk.close(self.io);
        // Re-scanned rather than trusted from `load` because in-memory state can
        // have moved since (this process's own appends). It deliberately does
        // NOT see another writer's post-load appends — those lines were never
        // folded, and this compact truncates them either way; that hazard is
        // what "orchestrator-only, serialized, never while worktrees are in
        // flight" buys off, not something a rescan here could catch.
        try self.collectGhostTasks();

        // Count log events before truncation.
        const log_events_bytes = try self.readHandleAll(log_lk.f);
        defer self.gpa.free(log_events_bytes);
        const log_events_before = countLines(log_events_bytes);

        var sub = try self.dir.createDirPathOpen(self.io, tracker_subdir, .{});
        defer sub.close(self.io);

        // Hold the tombstone write lock for the WHOLE run: the originals read
        // below, the appends, and a refused compact's restore must all be one
        // critical section, or a concurrent `rule --stamp` amend lands between
        // the read and the rename and is erased. Reload under the lock so the
        // index reflects what a just-finished writer left.
        var tomb_lk = try self.lockTombstones(sub);
        defer if (tomb_lk) |*f| f.close(self.io);
        const took_lock = tomb_lk != null;
        if (took_lock) self.tomb_lock_held = true;
        defer if (took_lock) {
            self.tomb_lock_held = false;
        };
        if (took_lock) try self.loadTombstones();

        // Round-trip self-verify setup (01M0YESW6 — the last open silent-
        // data-loss class): fingerprint the CURRENT fold — the exact state
        // `serializeState` below is about to persist — BEFORE any write, so
        // it can be compared against a FRESH reload of what actually landed
        // on disk. See the verify block after the writes for the other half.
        self.diverged_on_verify.clearRetainingCapacity();
        var pre_fp = try self.fingerprintLiveTasks(self.gpa);
        defer pre_fp.deinit(self.gpa);

        // Snapshot the ORIGINAL bytes (if any) before anything destructive
        // happens: `atomicWrite`'s rename discards the old inode's content,
        // so this in-memory copy is the only way to restore on a failed
        // verify, and it doubles as the source for the pre-compact backup.
        const orig_snapshot = sub.readFileAlloc(self.io, snapshot_name, self.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (orig_snapshot) |b| self.gpa.free(b);
        // Through the handle we hold locked, never a second one: a mandatory
        // lock (Windows) would refuse the second.
        const orig_log: []u8 = try self.readHandleAll(log_lk.f);
        defer self.gpa.free(orig_log);
        // The tombstone index is APPENDED to below, before the point of no
        // return — so a failed verify must restore it too, or a refused compact
        // would leave behind tombstones for tasks that are still live. That is
        // the one direction this index must never get wrong: a tombstone for a
        // live id would make `show` report a live task as compacted.
        const orig_tombstones = sub.readFileAlloc(self.io, tombstones_name, self.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (orig_tombstones) |b| self.gpa.free(b);
        // Likewise the bodies file, appended to before the point of no return.
        const orig_bodies = sub.readFileAlloc(self.io, tombstone_bodies_name, self.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (orig_bodies) |b| self.gpa.free(b);

        // Bounded pre-compact backup, taken from the same original bytes,
        // BEFORE the rewrite. Recovery today is git archaeology across
        // worktree merges — exactly how the 01KZTV44M loss stayed invisible
        // for weeks; this gives a same-machine fallback that needs no git
        // history and no reconstructed worktree at all.
        try self.writeBackup(sub, orig_snapshot, orig_log, orig_tombstones, orig_bodies);
        if (builtin.is_test) {
            if (self.test_in_compact_window) |h| h.run(h.ctx);
        }

        // Step 0: spool the ghosts' log lines, durable BEFORE anything is
        // rewritten. Nothing this compaction discards is destroyed — a
        // clobbered/mis-resolved snapshot (the one ghost cause where the add
        // really was worth recovering) is repaired by restoring the snapshot
        // from git and appending the spool back onto the log, ids intact.
        const quarantined = try self.quarantineGhosts(sub, orig_log);

        // Step 0b: entomb every task this run is about to erase, likewise
        // durable BEFORE the rewrite (01M2M2K1J). This is the ONLY moment the
        // information exists in memory: after the snapshot is rewritten the
        // task, its title and its edges are gone from every file in
        // `.tracker/`, and the only remaining record is git history — which the
        // dangling-id lint proves is recoverable but costs ~31 s per query.
        var tomb_armed = true;
        errdefer if (tomb_armed) self.restoreTombstoneFiles(sub, orig_tombstones, orig_bodies) catch {};
        const tombstoned = blk: {
            const now: i64 = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
            const rows = try self.collectableRows(self.gpa, now);
            defer self.gpa.free(rows);
            // The FINAL bodies first (01M3YMBZP): the fold's body, appendBody
            // deltas included, is in memory only now. Written ahead of the
            // index so no tombstone ever exists whose body write was skipped.
            const body_rows = try self.gpa.alloc(BodyRow, rows.len);
            defer self.gpa.free(body_rows);
            for (rows, body_rows) |r, *br| br.* = .{ .id = r.id, .body = self.tasks.get(key(r.id)).?.body };
            _ = try self.appendTombstoneBodies(sub, body_rows);
            break :blk (try self.appendTombstones(sub, rows)).total();
        };

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);
        const live = try self.serializeState(&buf);

        // Step 1: new snapshot, durable before we touch the log.
        try self.atomicWrite(sub, snapshot_name, buf.items);
        // From here until the empty log is renamed in, a failure leaves the
        // NEW snapshot (without the tasks this run collected) over the OLD log:
        // a fresh load would show a dropped-then-collected task as a ghost.
        // Put the original snapshot back, BEFORE the tombstones (errdefers run
        // in reverse); if it cannot be restored, leave the tombstones alone
        // too, rather than pair the new snapshot with the original index.
        var snap_armed = true;
        errdefer if (snap_armed) {
            const restored = if (orig_snapshot) |b|
                self.atomicWrite(sub, snapshot_name, b)
            else
                sub.deleteFile(self.io, snapshot_name) catch {};
            if (restored) |_| {} else |_| tomb_armed = false;
        };

        // Step 2: truncate the log. A crash between here and step 1 leaves the
        // old log intact; crash-safe re-fold described in the doc above.
        // The new, empty log is locked BEFORE it is renamed into place and
        // stays locked until compact returns: a writer arriving after the
        // rename blocks on it through the verify and any rollback, rather than
        // appending into a log a rollback is about to overwrite.
        var new_log = try self.replaceLogLocked(sub, "");
        defer new_log.close(self.io);
        // The new state is on disk the moment the rename returns: disarm
        // BEFORE anything else can fail, or an error in `setLoadedLog` would
        // restore the old snapshot over the new empty log and lose every
        // event since the previous compact. A later error is the verify's.
        tomb_armed = false;
        snap_armed = false;
        try self.setLoadedLog(sub, "");
        if (builtin.is_test) {
            if (self.test_in_verify_window) |h| h.run(h.ctx);
        }

        // Round-trip self-verify: reload FRESH from exactly what was just
        // written (never trust `self` for the "after" side — the whole point
        // is to catch the rewrite itself, or the reload path, corrupting
        // something) and confirm every task fingerprinted above survives with
        // an identical fingerprint. A task that was legitimately GC'd
        // (dropped/archived/ghost) was never in `pre_fp` to begin with — see
        // `fingerprintLiveTasks` — so this can only fire on a task compact was
        // contracted to KEEP.
        const verify_failed = blk: {
            var check = Store.open(self.gpa, self.io, self.dir);
            defer check.deinit();
            check.loadThrough(new_log) catch {
                // An unreadable post-write state is itself the worst-case
                // divergence — treat it as a full failure rather than
                // silently skipping the check.
                break :blk true;
            };
            var post_fp = check.fingerprintLiveTasks(self.gpa) catch break :blk true;
            defer post_fp.deinit(self.gpa);

            var it = pre_fp.iterator();
            while (it.next()) |entry| {
                const post_val = post_fp.get(entry.key_ptr.*);
                if (post_val == null or post_val.? != entry.value_ptr.*) {
                    self.diverged_on_verify.append(self.gpa, .{ .text = entry.key_ptr.* }) catch {};
                }
            }
            break :blk self.diverged_on_verify.items.len != 0;
        };

        if (verify_failed) {
            std.sort.pdq(Ulid, self.diverged_on_verify.items, {}, Ulid.lessThan);
            // Restore the pre-compact files exactly, so a failed compact
            // leaves no trace of the rewrite — a first-ever compact (no
            // prior snapshot/log) restores to "absent" rather than leaving a
            // corrupt file where none existed.
            //
            // The LOG first: the old log over the new snapshot re-folds to the
            // same state (every event is idempotent), whereas the old snapshot
            // under the new empty log would silently lose every pre-compact
            // event, so a crash or ENOSPC between the two steps must land on the
            // first. Atomic, like the forward path: the original bytes go into a
            // NEW locked temp file renamed over the log while `new_log` is still
            // held. The old handle is released only once the restored file is in
            // place and locked.
            const restored = try self.replaceLogLocked(sub, orig_log);
            new_log.close(self.io);
            new_log = restored;
            // Every remaining step runs even if one fails, then the first error
            // wins: an unrestored snapshot must not also strand the tombstones.
            var first: ?anyerror = null;
            var snap_restored = true;
            if (orig_snapshot) |b| self.atomicWrite(sub, snapshot_name, b) catch |e| {
                first = e;
                snap_restored = false;
            } else sub.deleteFile(self.io, snapshot_name) catch {};
            // After the snapshot: it records both files' identity.
            self.setLoadedLog(sub, orig_log) catch |e| {
                if (first == null) first = e;
            };
            // Only when the snapshot is back: the new snapshot paired with the
            // original tombstones would name collected tasks as never gone.
            if (snap_restored) self.restoreTombstoneFiles(sub, orig_tombstones, orig_bodies) catch |e| {
                if (first == null) first = e;
            };
            if (first) |e| return e;
            return error.CompactVerifyFailed;
        }

        return .{
            .live_tasks = live,
            .log_events_before = log_events_before,
            .ghosts = self.ghost_tasks.items.len,
            .quarantined_lines = quarantined,
            .tombstoned = tombstoned,
        };
    }

    /// Put the tombstone index and bodies files back to their pre-compact bytes
    /// (absent when they were absent). Both are attempted; the first error wins.
    fn restoreTombstoneFiles(self: *Store, sub: Io.Dir, orig_tombstones: ?[]const u8, orig_bodies: ?[]const u8) !void {
        var first: ?anyerror = null;
        if (orig_tombstones) |b| self.atomicWrite(sub, tombstones_name, b) catch |e| {
            first = e;
        } else sub.deleteFile(self.io, tombstones_name) catch {};
        if (orig_bodies) |b| self.atomicWrite(sub, tombstone_bodies_name, b) catch |e| {
            if (first == null) first = e;
        } else sub.deleteFile(self.io, tombstone_bodies_name) catch {};
        if (first) |e| return e;
    }

    /// Create `.log.jsonl.tmp.<hex>` holding `bytes`, locked exclusively and
    /// synced, and rename it over `log.jsonl`; the returned handle IS the log's
    /// inode and keeps the lock. A failure removes the temp file (it matches the
    /// `.*.tmp.*` pattern in every store's `.gitignore`, but a leftover is still
    /// litter).
    fn replaceLogLocked(self: *Store, sub: Io.Dir, bytes: []const u8) !Io.File {
        if (builtin.is_test) try self.testFault(log_name);
        var tmp_buf: [tmp_name_max]u8 = undefined;
        const tmp_name = self.tmpNameFor(&tmp_buf, log_name);
        var f = try sub.createFile(self.io, tmp_name, .{ .read = true, .truncate = true, .lock = .none });
        errdefer {
            f.close(self.io);
            sub.deleteFile(self.io, tmp_name) catch {};
        }
        try self.lockExclusive(f);
        if (bytes.len != 0) try f.writePositionalAll(self.io, bytes, 0);
        try f.sync(self.io);
        try sub.rename(tmp_name, sub, log_name, self.io);
        return f;
    }

    /// Directory name for one pre-compact backup run, under
    /// `.tracker/backup/`: the millisecond epoch, zero-padded to a fixed
    /// width so lexicographic order agrees with chronological order (see
    /// `evictOldBackups`, which relies on that for eviction-oldest-first).
    fn backupDirName(self: *Store, buf: []u8) []const u8 {
        const ts: i64 = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        // Unsigned before formatting: `{d:0>20}` on a SIGNED integer reserves
        // a sign column and zero-pads around it, printing a literal `+` for
        // every positive timestamp (the exact footgun `22b02f7` already
        // fixed once for a different formatted timestamp in this repo). A
        // wall-clock ms epoch is never negative, so the cast is lossless.
        const ts_u: u64 = std.math.cast(u64, ts) orelse 0;
        return std.mem.print(buf, "{d:0>20}", .{ts_u}) catch unreachable;
    }

    /// Copy the pre-compact `snapshot.jsonl`/`log.jsonl`/`tombstones.jsonl`/
    /// `tombstone-bodies.jsonl` bytes (whichever existed) into a fresh `.tracker/backup/<ts>/` run dir
    /// BEFORE compact does anything destructive, then evict down to
    /// `config.backup_retain`.
    fn writeBackup(self: *Store, sub: Io.Dir, orig_snapshot: ?[]const u8, orig_log: []const u8, orig_tombstones: ?[]const u8, orig_bodies: ?[]const u8) !void {
        // `.iterate = true`: `evictOldBackups` below scans this dir's entries,
        // which requires the handle to have been opened with iteration
        // capability (a handle opened without it fails the scan with BADF,
        // not an empty listing).
        var backup_root = try sub.createDirPathOpen(self.io, backup_subdir, .{ .open_options = .{ .iterate = true } });
        defer backup_root.close(self.io);

        var name_buf: [20]u8 = undefined;
        const name = self.backupDirName(&name_buf);

        // Collision-avoid: two compacts landing in the same millisecond (a
        // fast host-unit test loop can do this; real usage is orchestrator-
        // paced and rare) get a numeric suffix rather than one clobbering the
        // other's backup.
        // {20 digits}-{up to 20 digits of usize}
        var final_name_buf: [20 + 1 + 20]u8 = undefined;
        var final_name: []const u8 = name;
        var suffix: usize = 0;
        while (true) {
            const exists = existsBlk: {
                var d = backup_root.openDir(self.io, final_name, .{}) catch |e| switch (e) {
                    error.FileNotFound => break :existsBlk false,
                    else => return e,
                };
                d.close(self.io);
                break :existsBlk true;
            };
            if (!exists) break;
            suffix += 1;
            final_name = std.mem.print(&final_name_buf, "{s}-{d}", .{ name, suffix }) catch unreachable;
        }

        var run_dir = try backup_root.createDirPathOpen(self.io, final_name, .{});
        defer run_dir.close(self.io);

        if (orig_snapshot) |b| try self.atomicWrite(run_dir, snapshot_name, b);
        try self.atomicWrite(run_dir, log_name, orig_log);
        if (orig_tombstones) |b| try self.atomicWrite(run_dir, tombstones_name, b);
        if (orig_bodies) |b| try self.atomicWrite(run_dir, tombstone_bodies_name, b);

        try self.evictOldBackups(backup_root);
    }

    /// Evict `.tracker/backup/` run dirs beyond `config.backup_retain`,
    /// oldest first. Run-dir names are zero-padded millisecond timestamps
    /// (`backupDirName`), so a plain lexicographic sort is chronological.
    fn evictOldBackups(self: *Store, backup_root: Io.Dir) !void {
        const retain = self.config.backup_retain;

        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| self.gpa.free(n);
            names.deinit(self.gpa);
        }

        var it = backup_root.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            try names.append(self.gpa, try self.gpa.dupe(u8, entry.name));
        }
        std.sort.pdq([]const u8, names.items, {}, lessThanStr);

        if (names.items.len <= retain) return;
        const n_to_evict = names.items.len - retain;
        for (names.items[0..n_to_evict]) |old| {
            try backup_root.deleteTree(self.io, old);
        }
    }

    /// A whole-task content fingerprint used by `compact`'s round-trip
    /// self-verify. Built from the SAME canonicalization `serializeState`
    /// uses to persist a task — title/body/tags/short/state/priority/
    /// docrefs/arc-declared/arc-standing, plus this id's OWN `needs`/`in`
    /// edges with a collectable endpoint excluded exactly as
    /// `serializeState` excludes it — so two fingerprints matching means
    /// "compact would write identical bytes for this id", and a mismatch
    /// names precisely the id whose persisted content changed underneath the
    /// rewrite. A single hash rather than a struct of hashes: the equality
    /// check this feeds is plain `u64 == u64`.
    fn taskFingerprint(
        self: *Store,
        buf: *std.ArrayList(u8),
        gc_set: *const std.AutoHashMapUnmanaged(Key, void),
        id: Ulid,
        t: Task,
    ) !u64 {
        buf.clearRetainingCapacity();
        try buf.print(self.gpa, "title\x00{s}\x00body\x00{s}\x00state\x00{s}\x00holder\x00{s}\x00lease_ts\x00{d}\x00priority\x00{d}\x00short\x00{s}\x00declared\x00{}\x00standing\x00{}\x00decision\x00{}\x00", .{
            t.title,
            t.body,
            @tagName(t.state),
            t.holder orelse "\x01",
            t.lease_ts,
            t.priority,
            t.short orelse "\x01",
            self.declared_arcs.contains(key(id)),
            self.standing_arcs.contains(key(id)),
            self.declared_decisions.contains(key(id)),
        });

        // Tags: sorted, order-independent (a re-fold may reorder them).
        {
            const tags = try self.gpa.dupe([]const u8, t.tags.items);
            defer self.gpa.free(tags);
            std.sort.pdq([]const u8, tags, {}, lessThanStr);
            try buf.appendSlice(self.gpa, "tags\x00");
            for (tags) |tg| try buf.print(self.gpa, "{s}\x00", .{tg});
        }

        // Docrefs: sorted by (doc_id, section_id), order-independent.
        {
            const drs = try self.gpa.dupe(model.DocRef, t.docrefs.items);
            defer self.gpa.free(drs);
            std.sort.pdq(model.DocRef, drs, {}, docrefLessThan);
            try buf.appendSlice(self.gpa, "docrefs\x00");
            for (drs) |dr| try buf.print(self.gpa, "{s}\x00{s}\x00", .{ dr.doc_id, dr.section_id orelse "\x01" });
        }

        // `needs` edges OWNED by this id (from == id), skipping a collectable
        // endpoint exactly as `serializeState` does — an edge compact is
        // contracted to drop must never register as a divergence.
        {
            var tos: std.ArrayList(Ulid) = .empty;
            defer tos.deinit(self.gpa);
            for (self.needs.items) |e| {
                if (!e.from.eql(id)) continue;
                if (gc_set.contains(key(e.from)) or gc_set.contains(key(e.to))) continue;
                try tos.append(self.gpa, e.to);
            }
            std.sort.pdq(Ulid, tos.items, {}, Ulid.lessThan);
            try buf.appendSlice(self.gpa, "needs\x00");
            for (tos.items) |to| try buf.print(self.gpa, "{s}\x00", .{&to.text});
        }

        // `in` edges OWNED by this id (task == id), same collectable-endpoint
        // exclusion, carrying `seq` (an edge attribute, not just membership).
        {
            var ins_here: std.ArrayList(In) = .empty;
            defer ins_here.deinit(self.gpa);
            for (self.ins.items) |e| {
                if (!e.task.eql(id)) continue;
                if (gc_set.contains(key(e.task)) or gc_set.contains(key(e.arc))) continue;
                try ins_here.append(self.gpa, e);
            }
            std.sort.pdq(In, ins_here.items, {}, inLessThan);
            try buf.appendSlice(self.gpa, "in\x00");
            for (ins_here.items) |e| try buf.print(self.gpa, "{s}\x00{d}\x00", .{ &e.arc.text, e.seq });
        }

        // `raises` edges OWNED by this id (task == id), same collectable-
        // endpoint exclusion. WITHOUT THIS a compact that silently dropped
        // every raises edge would PASS the round-trip verify — the exact
        // silent-loss class 01M0YESW6 exists to catch.
        {
            var raised: std.ArrayList(Ulid) = .empty;
            defer raised.deinit(self.gpa);
            for (self.raises_edges.items) |e| {
                if (!e.task.eql(id)) continue;
                if (gc_set.contains(key(e.task)) or gc_set.contains(key(e.decision))) continue;
                try raised.append(self.gpa, e.decision);
            }
            std.sort.pdq(Ulid, raised.items, {}, Ulid.lessThan);
            try buf.appendSlice(self.gpa, "raises\x00");
            for (raised.items) |d| try buf.print(self.gpa, "{s}\x00", .{&d.text});
        }

        return std.hash.Wyhash.hash(0, buf.items);
    }

    fn docrefLessThan(_: void, lhs: model.DocRef, rhs: model.DocRef) bool {
        const c = std.mem.order(u8, lhs.doc_id, rhs.doc_id);
        if (c != .eq) return c == .lt;
        const ls = lhs.section_id orelse "";
        const rs = rhs.section_id orelse "";
        return std.mem.lessThan(u8, ls, rs);
    }

    /// Build the id->collectable set (dropped/archived/ghost) for the
    /// CURRENT in-memory fold — the one GC classification, shared by
    /// `serializeState` and the fingerprint's edge exclusion.
    fn buildGcSet(self: *Store, alloc: std.mem.Allocator) !std.AutoHashMapUnmanaged(Key, void) {
        var gc_set: std.AutoHashMapUnmanaged(Key, void) = .empty;
        errdefer gc_set.deinit(alloc);
        var it = self.tasks.iterator();
        while (it.next()) |entry| {
            if (isCollectable(entry.value_ptr.*)) try gc_set.put(alloc, entry.key_ptr.*, {});
        }
        return gc_set;
    }

    /// Fingerprint every LIVE (non-collectable) task in the CURRENT in-memory
    /// fold, keyed by id. Used both before `compact` rewrites anything
    /// (against `self`, already loaded) and after (against a freshly
    /// reloaded `Store` reading exactly what was just written) — see
    /// `compact`. A dropped/archived/ghost task is never a key in the
    /// returned map, which is what makes "diff the two maps" automatically
    /// exclude legitimate GC from the comparison.
    fn fingerprintLiveTasks(self: *Store, alloc: std.mem.Allocator) !std.AutoHashMapUnmanaged(Key, u64) {
        var gc_set = try self.buildGcSet(alloc);
        defer gc_set.deinit(alloc);

        var out: std.AutoHashMapUnmanaged(Key, u64) = .empty;
        errdefer out.deinit(alloc);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);

        var it = self.tasks.iterator();
        while (it.next()) |entry| {
            if (isCollectable(entry.value_ptr.*)) continue;
            const fp = try self.taskFingerprint(&buf, &gc_set, entry.value_ptr.id, entry.value_ptr.*);
            try out.put(alloc, entry.key_ptr.*, fp);
        }
        return out;
    }

    /// Move every log line that references a ghost id into `quarantine.jsonl`
    /// (appended under a header line naming the run and the ids), returning how
    /// many lines were spooled. A no-op returning 0 when there are no ghosts —
    /// the file is never created for a clean store.
    ///
    /// The header is itself a JSON line with an `"op"` trk does not know, so if
    /// a human ever cats the spool back onto the log to recover it, the header
    /// is skip-and-warned by `load` rather than breaking the fold (see
    /// `skipped_unknown_ops`) — and the real events around it apply.
    ///
    /// A line that fails to decode is left alone: its op is unknown, so which
    /// id it belongs to is unknowable, and guessing would spool a newer
    /// binary's event on no evidence.
    fn quarantineGhosts(self: *Store, sub: Io.Dir, bytes: []const u8) !usize {
        if (self.ghost_tasks.items.len == 0) return 0;

        var ghosts: std.AutoHashMapUnmanaged(Key, void) = .empty;
        defer ghosts.deinit(self.gpa);
        for (self.ghost_tasks.items) |id| try ghosts.put(self.gpa, key(id), {});

        var spool: std.ArrayList(u8) = .empty;
        defer spool.deinit(self.gpa);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const ev = codec.decode(self.gpa, trimmed) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => continue,
            };
            defer codec.freeEvent(self.gpa, ev);
            var hit = false;
            for (model.eventTaskIds(ev)) |maybe| {
                if (maybe) |id| {
                    if (ghosts.contains(key(id))) hit = true;
                }
            }
            if (!hit) continue;
            try spool.appendSlice(self.gpa, trimmed);
            try spool.append(self.gpa, '\n');
            n += 1;
        }
        if (n == 0) return 0;

        // Hand-rolled JSON, deterministic key order — same rule as the codec.
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try self.seedAppend(sub, quarantine_name, &out);
        try out.print(self.gpa, "{{\"op\":\"quarantine\",\"ts\":{d},\"reason\":\"ghost\",\"ids\":[", .{
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        });
        for (self.ghost_tasks.items, 0..) |id, i| {
            if (i != 0) try out.appendSlice(self.gpa, ",");
            try out.print(self.gpa, "\"{s}\"", .{&id.text});
        }
        try out.appendSlice(self.gpa, "]}\n");
        try out.appendSlice(self.gpa, spool.items);
        try self.atomicWrite(sub, quarantine_name, out.items);
        return n;
    }

    /// Count non-empty lines in the log file (≈ events before compaction).
    /// Returns 0 if the log does not exist.
    fn countLines(bytes: []const u8) usize {
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (std.mem.trim(u8, line, " \t\r").len > 0) n += 1;
        }
        return n;
    }

    /// Emit current in-memory state as a minimal canonical event stream:
    ///   - one `add` per live task (not dropped, not archived), in ULID order
    ///   - `setState` for any non-open state (omitted for dropped/archived — they
    ///     are excluded entirely)
    ///   - `setPriority` if non-zero
    ///   - `docref` events per task
    ///   - `arcDeclare{declared:true}` if the task is in `declared_arcs`
    ///   - `dep` edges sorted by (from, to) — skipped if either endpoint is gone
    ///   - `in`  edges sorted by (task, arc) — skipped if either endpoint is gone
    ///
    /// `dropped` (won't-do, retention ruling), `archived` (completed + recorded
    /// in the changelog) and GHOST nodes (no `add` ever folded — see
    /// `ghost_tasks`) are all GC'd here: compaction is where a task with no
    /// structural future physically leaves the store. Emitting a ghost would be
    /// worse than dropping it — the `add` this writes is what turns a husk into
    /// a task nothing can tell apart from a real one.
    ///
    /// Tags within each `add` are **sorted** so the output is byte-identical for
    /// the same logical state (two compactions produce the same bytes — testable).
    ///
    /// Returns the count of live tasks written.
    fn serializeState(self: *Store, buf: *std.ArrayList(u8)) !usize {
        const all_ids = try self.sortedTaskIds(self.gpa);
        defer self.gpa.free(all_ids);

        // Build a set of GC'd (dropped, archived, or ghost) task keys so edge
        // filtering is O(1) and a graduated/abandoned/never-added task drops out
        // of the snapshot along with every edge that touched it.
        var gc_set = try self.buildGcSet(self.gpa);
        defer gc_set.deinit(self.gpa);

        var live: usize = 0;
        for (all_ids) |id| {
            const t = self.tasks.get(key(id)).?;
            if (isCollectable(t)) continue; // dropped/archived/ghost: excluded

            // Sort tags for determinism before folding them into the `add`.
            const tag_slice = try self.gpa.alloc([]const u8, t.tags.items.len);
            defer self.gpa.free(tag_slice);
            for (t.tags.items, 0..) |tg, i| tag_slice[i] = tg;
            std.sort.pdq([]const u8, tag_slice, {}, lessThanStr);

            // .short is carried through VERBATIM — this is the fix for the
            // instability bug: a compact must never let a task's frozen short
            // silently regress to a shorter/different dynamically-computed
            // value just because the live id set shrank.
            // TEST-ONLY sabotage seam (see `test_sabotage_body`'s doc): comptime-
            // eliminated in a non-test build, so `persisted_body` is always
            // `t.body` there.
            const persisted_body = if (builtin.is_test) blk: {
                if (self.test_sabotage_body) |s| {
                    if (s.id.eql(id)) break :blk s.replacement;
                }
                break :blk t.body;
            } else t.body;
            try self.emit(buf, .{
                .add = .{
                    .id = id,
                    .title = t.title,
                    .body = persisted_body,
                    .tags = tag_slice,
                    .short = t.short,
                    // The task's watermark: the newest event ts this state
                    // incorporates. Replay uses it to withhold a stale event that a
                    // later union-merge drags back in (01M0EM3G6). Carried forward
                    // rather than recomputed, so a task nothing has touched since an
                    // earlier compact keeps the bar it already had.
                    .wm = @max(t.last_ts, t.watermark),
                    // Exact time of the newest body write, so `stale-rulings`
                    // survives a compact without the watermark lower bound.
                    .body_ts = t.body_ts,
                },
            });
            if (t.state != .open)
                // A lease keeps its holder and its age across the rewrite; any
                // state keeps WHEN it was entered (`state_ts`, equal to
                // `lease_ts` for a lease), so `stale-rulings` still knows the
                // exact ruling moment after a compact. Folding this ts raises
                // the task's `last_ts` to at most its watermark, which
                // `stampTs` already floors on, so no key floor moves.
                try self.emit(buf, .{ .setState = .{
                    .id = id,
                    .state = t.state,
                    .holder = t.holder,
                    .ts = t.state_ts,
                } });
            if (t.priority != 0)
                try self.emit(buf, .{ .setPriority = .{ .id = id, .priority = t.priority } });
            for (t.docrefs.items) |dr|
                try self.emit(buf, .{ .docref = .{
                    .id = id,
                    .doc_id = dr.doc_id,
                    .section_id = dr.section_id,
                } });
            if (t.ruled_by) |by|
                try self.emit(buf, .{ .setRuling = .{ .id = id, .by = by, .cites = t.cites } });
            if (self.declared_arcs.contains(key(id)))
                try self.emit(buf, .{ .arcDeclare = .{ .id = id, .declared = true } });
            if (self.standing_arcs.contains(key(id)))
                try self.emit(buf, .{ .arcStanding = .{ .id = id, .standing = true } });
            if (self.declared_decisions.contains(key(id)))
                try self.emit(buf, .{ .decisionDeclare = .{ .id = id, .declared = true } });
            live += 1;
        }

        // `dep` edges: stable (from, to) order; skip dropped endpoints.
        const sorted_needs = try self.gpa.dupe(Needs, self.needs.items);
        defer self.gpa.free(sorted_needs);
        std.sort.pdq(Needs, sorted_needs, {}, needsLessThan);
        for (sorted_needs) |e| {
            if (gc_set.contains(key(e.from))) continue;
            if (gc_set.contains(key(e.to))) continue;
            try self.emit(buf, .{ .dep = .{ .from = e.from, .to = e.to } });
        }

        // `in` edges: stable (task, arc) order; skip dropped endpoints.
        const sorted_ins = try self.gpa.dupe(In, self.ins.items);
        defer self.gpa.free(sorted_ins);
        std.sort.pdq(In, sorted_ins, {}, inLessThan);
        for (sorted_ins) |e| {
            if (gc_set.contains(key(e.task))) continue;
            if (gc_set.contains(key(e.arc))) continue;
            try self.emit(buf, .{ .in = .{ .task = e.task, .arc = e.arc, .seq = e.seq } });
        }

        // `raises` edges: stable (task, decision) order; skip collected
        // endpoints, for the same reason the two above do — a surviving edge to
        // a collected id re-materializes it as a ghost on the next load.
        const sorted_raises = try self.gpa.dupe(Raises, self.raises_edges.items);
        defer self.gpa.free(sorted_raises);
        std.sort.pdq(Raises, sorted_raises, {}, raisesLessThan);
        for (sorted_raises) |e| {
            if (gc_set.contains(key(e.task))) continue;
            if (gc_set.contains(key(e.decision))) continue;
            try self.emit(buf, .{ .raises = .{ .task = e.task, .decision = e.decision } });
        }

        // `setDocPath` entries: sorted by doc_id for determinism.
        // Collect all keys into a slice, sort, then emit in order.
        const n_docs = self.doc_paths.count();
        if (n_docs > 0) {
            const doc_ids = try self.gpa.alloc([]const u8, n_docs);
            defer self.gpa.free(doc_ids);
            var it = self.doc_paths.keyIterator();
            var i: usize = 0;
            while (it.next()) |dk| : (i += 1) doc_ids[i] = dk.*;
            std.sort.pdq([]const u8, doc_ids, {}, lessThanStr);
            for (doc_ids) |doc_id| {
                const path = self.doc_paths.get(doc_id).?;
                try self.emit(buf, .{ .setDocPath = .{ .doc_id = doc_id, .path = path } });
            }
        }

        return live;
    }

    /// A state that compaction physically GCs from the snapshot: `dropped`
    /// (won't-do) or `archived` (completed + recorded in the changelog).
    fn isGarbage(s: State) bool {
        return s == .dropped or s == .archived;
    }

    /// Everything compaction GCs: a garbage STATE, or a GHOST — a node the fold
    /// only ever saw referenced, never `add`ed. The ghost's `open` state is an
    /// artifact of `ensureNode`'s default, not a judgment anyone made about it,
    /// so state alone can't classify it. See `ghost_tasks` and `compact`.
    fn isCollectable(t: Task) bool {
        return isGarbage(t.state) or !t.has_add;
    }

    pub fn lessThanStr(_: void, lhs: []const u8, rhs: []const u8) bool {
        return std.mem.lessThan(u8, lhs, rhs);
    }

    fn needsLessThan(_: void, lhs: Needs, rhs: Needs) bool {
        const cf = std.mem.order(u8, &lhs.from.text, &rhs.from.text);
        if (cf != .eq) return cf == .lt;
        return std.mem.lessThan(u8, &lhs.to.text, &rhs.to.text);
    }

    fn inLessThan(_: void, lhs: In, rhs: In) bool {
        const ct = std.mem.order(u8, &lhs.task.text, &rhs.task.text);
        if (ct != .eq) return ct == .lt;
        return std.mem.lessThan(u8, &lhs.arc.text, &rhs.arc.text);
    }

    fn raisesLessThan(_: void, lhs: Raises, rhs: Raises) bool {
        const ct = std.mem.order(u8, &lhs.task.text, &rhs.task.text);
        if (ct != .eq) return ct == .lt;
        return std.mem.lessThan(u8, &lhs.decision.text, &rhs.decision.text);
    }

    fn emit(self: *Store, buf: *std.ArrayList(u8), ev: Event) !void {
        try codec.encode(buf, self.gpa, ev);
        try buf.append(self.gpa, '\n');
    }

    // ----------------------------------------------------------------- queries

    /// Look up a doc_id in the registry. Returns the repo-relative path if
    /// registered, or null if the doc_id has never been set. The returned slice
    /// is arena-owned and valid for the lifetime of the Store.
    pub fn docPath(self: *Store, doc_id: []const u8) ?[]const u8 {
        return self.doc_paths.get(doc_id);
    }

    /// All tasks that directly need `id` (the reverse of `dep` edges — tasks
    /// whose `from` points at `id`). Caller owns the returned slice.
    /// Sorted ascending by Ulid for deterministic output.
    pub fn reverseDeps(self: *Store, alloc: std.mem.Allocator, id: Ulid) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        errdefer out.deinit(alloc);
        for (try self.needsTo(id)) |e| try out.append(alloc, e.from);
        const s = try out.toOwnedSlice(alloc);
        std.sort.pdq(Ulid, s, {}, Ulid.lessThan);
        return s;
    }

    /// A raw log entry for `trk log` (event history view).
    pub const LogEntry = struct {
        ts: i64,
        op: model.Op,
        /// The primary task id for this event (null for setDocPath which has no task id).
        task_id: ?Ulid,
        /// Human-readable summary of the event. gpa-owned; caller frees.
        summary: []const u8,
    };

    /// Read the raw event log (snapshot + log) in file order, returning a slice of
    /// LogEntry. Caller owns the slice and must free each `summary` plus the slice
    /// itself. Events are returned in file order (snapshot first, then log).
    pub fn readLogEntries(self: *Store, alloc: std.mem.Allocator) ![]LogEntry {
        var out: std.ArrayList(LogEntry) = .empty;
        const pair = try self.readStoreBytes();
        defer if (pair.snap) |b| self.gpa.free(b);
        defer if (pair.log) |b| self.gpa.free(b);
        if (pair.snap) |b| try collectLogEntries(&out, alloc, b);
        if (pair.log) |b| try collectLogEntries(&out, alloc, b);
        return out.toOwnedSlice(alloc);
    }

    fn collectLogEntries(out: *std.ArrayList(LogEntry), alloc: std.mem.Allocator, bytes: []const u8) !void {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const ev = codec.decode(alloc, trimmed) catch |e| {
                if (e == error.OutOfMemory) return e;
                continue;
            };
            defer codec.freeEvent(alloc, ev);

            var ts: i64 = 0;
            var task_id: ?Ulid = null;
            const summary = switch (ev) {
                .add => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("add: {s}", .{x.title});
                },
                .setState => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk if (x.holder) |h|
                        try alloc.print("state -> {s} (held by {s})", .{ x.state.toString(), h })
                    else
                        try alloc.print("state -> {s}", .{x.state.toString()});
                },
                .dep => |x| blk: {
                    ts = x.ts;
                    task_id = x.from;
                    break :blk try alloc.print("dep: {s} needs {s}", .{ x.from.slice(), x.to.slice() });
                },
                .undep => |x| blk: {
                    ts = x.ts;
                    task_id = x.from;
                    break :blk try alloc.print("undep: {s} no longer needs {s}", .{ x.from.slice(), x.to.slice() });
                },
                .in => |x| blk: {
                    ts = x.ts;
                    task_id = x.task;
                    break :blk try alloc.dupe(u8, "in arc");
                },
                .unin => |x| blk: {
                    ts = x.ts;
                    task_id = x.task;
                    break :blk try alloc.print("unin: {s} no longer in {s}", .{ x.task.slice(), x.arc.slice() });
                },
                .setPriority => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("priority -> {d}", .{x.priority});
                },
                .tag => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("tag: +{s}", .{x.tag});
                },
                .untag => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("tag: -{s}", .{x.tag});
                },
                .setTitle => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("title -> {s}", .{x.title});
                },
                .setBody => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.dupe(u8, "body updated");
                },
                .appendBody => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("body appended (+{d} bytes)", .{x.text.len});
                },
                .docref => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("docref: {s}", .{x.doc_id});
                },
                .undocref => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("docref: -{s}", .{x.doc_id});
                },
                .setDocPath => |x| blk: {
                    ts = x.ts;
                    task_id = null;
                    break :blk try alloc.print("docpath: {s} -> {s}", .{ x.doc_id, x.path });
                },
                .arcDeclare => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("arc: {s}", .{if (x.declared) "declared" else "undeclared"});
                },
                .arcStanding => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("arc: {s}", .{if (x.standing) "marked standing" else "unmarked standing"});
                },
                .setShort => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("short frozen: {s}", .{x.short});
                },
                .setRuling => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("ruling: by {s}, {d} cite(s)", .{ x.by, x.cites.len });
                },
                .release => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("release: lease held by {s}", .{x.holder});
                },
                .decisionDeclare => |x| blk: {
                    ts = x.ts;
                    task_id = x.id;
                    break :blk try alloc.print("decision: {s}", .{if (x.declared) "declared" else "retracted"});
                },
                .raises => |x| blk: {
                    ts = x.ts;
                    task_id = x.task;
                    break :blk try alloc.print("raises: {s} raised decision {s}", .{ x.task.slice(), x.decision.slice() });
                },
                .unraises => |x| blk: {
                    ts = x.ts;
                    task_id = x.task;
                    break :blk try alloc.print("unraises: {s} no longer raises {s}", .{ x.task.slice(), x.decision.slice() });
                },
            };
            try out.append(alloc, .{
                .ts = ts,
                .op = std.meta.activeTag(ev),
                .task_id = task_id,
                .summary = summary,
            });
        }
    }

    pub fn get(self: *Store, id: Ulid) ?Task {
        return self.tasks.get(key(id));
    }

    pub fn count(self: *Store) usize {
        return self.tasks.count();
    }

    /// Every task id, sorted ascending (ULID == chronological). Caller owns the
    /// slice. Used by the CLI for prefix resolution and `shortId` (it needs the
    /// full id set to find the shortest unambiguous prefix). A thin public
    /// wrapper over the internal `sortedTaskIds` — keeps the iteration order
    /// deterministic for the human projections.
    pub fn allIds(self: *Store, alloc: std.mem.Allocator) ![]Ulid {
        return self.sortedTaskIds(alloc);
    }

    fn sortedTaskIds(self: *Store, alloc: std.mem.Allocator) ![]Ulid {
        var ids = try alloc.alloc(Ulid, self.tasks.count());
        var it = self.tasks.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) ids[i] = .{ .text = k.* };
        std.sort.pdq(Ulid, ids, {}, Ulid.lessThan);
        return ids;
    }

    /// Derived adjacency over the live `needs`/`ins` edges, so per-task and
    /// per-arc questions are a hash lookup instead of a scan of the whole edge
    /// list. Each group keeps the edge list's own order (stable sort), so a
    /// caller sees exactly what the linear scan it replaces saw. Live means
    /// still in `needs_set`/`ins_index`: a slot awaiting the end-of-fold sweep
    /// (`defer_edge_removal`) is skipped, as the sweep would drop it.
    pub const GraphIndex = struct {
        arena: std.heap.ArenaAllocator,
        needs_from: std.AutoHashMapUnmanaged(Key, []const Needs) = .empty,
        needs_to: std.AutoHashMapUnmanaged(Key, []const Needs) = .empty,
        ins_task: std.AutoHashMapUnmanaged(Key, []const In) = .empty,
        ins_arc: std.AutoHashMapUnmanaged(Key, []const In) = .empty,
        /// task -> sorted arcs it belongs to; built on the first `arcsOf`.
        arcs_of: ?std.AutoHashMapUnmanaged(Key, []const Ulid) = null,
    };

    /// Forget the derived index. Called by every path that changes `needs` or
    /// `ins` (append, in-place `seq` update, removal, sweep, rollback pop).
    fn dropGraphIndex(self: *Store) void {
        if (self.graph_idx) |g| {
            g.arena.deinit();
            self.gpa.destroy(g);
            self.graph_idx = null;
        }
    }

    fn graphIndex(self: *Store) !*GraphIndex {
        if (self.graph_idx) |g| return g;
        const g = try self.gpa.create(GraphIndex);
        errdefer self.gpa.destroy(g);
        g.* = .{ .arena = std.heap.ArenaAllocator.init(self.gpa) };
        errdefer g.arena.deinit();
        const ga = g.arena.allocator();

        const nl = try ga.alloc(Needs, self.needs.items.len);
        var n: usize = 0;
        for (self.needs.items) |e| {
            if (!self.needs_set.contains(edgeKey(e.from, e.to))) continue;
            nl[n] = e;
            n += 1;
        }
        // Each grouping sorts its own copy in place.
        const nl2 = try ga.dupe(Needs, nl[0..n]);
        try groupBy(Needs, ga, nl[0..n], "from", &g.needs_from);
        try groupBy(Needs, ga, nl2, "to", &g.needs_to);

        const il = try ga.alloc(In, self.ins.items.len);
        var m: usize = 0;
        for (self.ins.items) |e| {
            if (!self.ins_index.contains(edgeKey(e.task, e.arc))) continue;
            il[m] = e;
            m += 1;
        }
        const il2 = try ga.dupe(In, il[0..m]);
        try groupBy(In, ga, il[0..m], "task", &g.ins_task);
        try groupBy(In, ga, il2, "arc", &g.ins_arc);

        self.graph_idx = g;
        self.graph_builds += 1;
        return g;
    }

    /// Stable-sort `items` by the ulid field `field`, then publish each run as
    /// a slice in `map`. Stable, so a run keeps the source list's order.
    fn groupBy(comptime T: type, ga: std.mem.Allocator, items: []T, comptime field: []const u8, map: *std.AutoHashMapUnmanaged(Key, []const T)) !void {
        const Ctx = struct {
            fn less(_: void, x: T, y: T) bool {
                return std.mem.lessThan(u8, &@field(x, field).text, &@field(y, field).text);
            }
        };
        std.sort.block(T, items, {}, Ctx.less);
        var i: usize = 0;
        while (i < items.len) {
            var j = i + 1;
            while (j < items.len and @field(items[j], field).eql(@field(items[i], field))) j += 1;
            try map.put(ga, key(@field(items[i], field)), items[i..j]);
            i = j;
        }
    }

    /// Live `needs` edges whose `from` is `id`, in list order. Borrowed: valid
    /// until the next mutation of the store.
    pub fn needsFrom(self: *Store, id: Ulid) ![]const Needs {
        return (try self.graphIndex()).needs_from.get(key(id)) orelse &.{};
    }

    /// Live `needs` edges whose `to` is `id` (its dependents), in list order.
    pub fn needsTo(self: *Store, id: Ulid) ![]const Needs {
        return (try self.graphIndex()).needs_to.get(key(id)) orelse &.{};
    }

    /// Live `in` edges of task `id`, in list order.
    pub fn insOfTask(self: *Store, id: Ulid) ![]const In {
        return (try self.graphIndex()).ins_task.get(key(id)) orelse &.{};
    }

    /// Live `in` edges into arc `arc` (its direct members), in list order.
    pub fn insOfArc(self: *Store, arc: Ulid) ![]const In {
        return (try self.graphIndex()).ins_arc.get(key(arc)) orelse &.{};
    }

    /// The `seq` of `task`'s `in` edge into `arc`, or null if it has none.
    pub fn arcSeq(self: *Store, task: Ulid, arc: Ulid) !?i32 {
        for (try self.insOfTask(task)) |e| {
            if (e.arc.eql(arc)) return e.seq;
        }
        return null;
    }

    /// Closure behind `membersOf`: seeds + `needs` reachability, unsorted, into
    /// `frontier` (the caller owns `seen` and `frontier`, both gpa-backed).
    fn arcClosure(self: *Store, g: *GraphIndex, arc: Ulid, seen: *std.AutoHashMapUnmanaged(Key, void), frontier: *std.ArrayList(Ulid)) !void {
        self.arc_closures += 1;
        // Seeds: the arc root + every direct `in arc` member.
        try self.pushUnseen(seen, frontier, arc);
        for (g.ins_arc.get(key(arc)) orelse &.{}) |e| try self.pushUnseen(seen, frontier, e.task);
        // Closure over `needs`: from a member `m`, every `to` of `m needs to`
        // is also a member (the prereq belongs to the arc).
        var i: usize = 0;
        while (i < frontier.items.len) : (i += 1) {
            for (g.needs_from.get(key(frontier.items[i])) orelse &.{}) |e| try self.pushUnseen(seen, frontier, e.to);
        }
    }

    /// All tasks in arc `arc`: direct `in arc` members, plus everything
    /// reachable from a member by following `needs` edges (a prereq of a member
    /// is in the arc). The arc root itself is included. Caller owns the slice.
    pub fn membersOf(self: *Store, alloc: std.mem.Allocator, arc: Ulid) ![]Ulid {
        const g = try self.graphIndex();
        var seen = std.AutoHashMapUnmanaged(Key, void){};
        defer seen.deinit(self.gpa);
        var frontier: std.ArrayList(Ulid) = .empty;
        defer frontier.deinit(self.gpa);
        try self.arcClosure(g, arc, &seen, &frontier);
        const out = try alloc.alloc(Ulid, frontier.items.len);
        @memcpy(out, frontier.items);
        std.sort.pdq(Ulid, out, {}, Ulid.lessThan);
        return out;
    }

    /// `membersOf(arc)` widened through nested arcs: every member that is itself
    /// an arc root contributes its own members, transitively (cycle-safe).
    /// Includes the roots. Caller owns the slice. Plain `membersOf` stops at a
    /// nested root, which is right for a listing of the arc's own slices but
    /// hides the work a nested arc holds from a holder leased the whole tree.
    pub fn membersOfNested(self: *Store, alloc: std.mem.Allocator, arc: Ulid) ![]Ulid {
        const g = try self.graphIndex();
        var seen = std.AutoHashMapUnmanaged(Key, void){};
        defer seen.deinit(self.gpa);
        var all: std.ArrayList(Ulid) = .empty;
        defer all.deinit(self.gpa);
        var todo: std.ArrayList(Ulid) = .empty;
        defer todo.deinit(self.gpa);
        try todo.append(self.gpa, arc);
        var expanded = std.AutoHashMapUnmanaged(Key, void){};
        defer expanded.deinit(self.gpa);
        while (todo.pop()) |root| {
            if ((try expanded.getOrPut(self.gpa, key(root))).found_existing) continue;
            const ms = try self.membersOf(self.gpa, root);
            defer self.gpa.free(ms);
            for (ms) |m| try self.pushUnseen(&seen, &all, m);
            // Nest ONLY through `in`: a root that is a direct `in` member of an
            // expanded root. A root reached by needs-reachability (root needs
            // root, a member needing another arc's task) is a different arc and
            // stays out: a needs edge on a root waits on its state, it never
            // derives membership.
            for (g.ins_arc.get(key(root)) orelse &.{}) |e| {
                if (self.isArc(e.task)) try todo.append(self.gpa, e.task);
            }
        }
        const out = try alloc.alloc(Ulid, all.items.len);
        @memcpy(out, all.items);
        std.sort.pdq(Ulid, out, {}, Ulid.lessThan);
        return out;
    }

    fn pushUnseen(self: *Store, seen: *std.AutoHashMapUnmanaged(Key, void), frontier: *std.ArrayList(Ulid), id: Ulid) !void {
        const gop = try seen.getOrPut(self.gpa, key(id));
        if (!gop.found_existing) try frontier.append(self.gpa, id);
    }

    /// task -> arcs index: every arc (any id that is an `in.arc`, and every arc
    /// root, so one built from `needs` edges alone counts too) closed ONCE,
    /// each member's list sorted ascending. Built on first use per index
    /// generation, so a whole command pays for one closure per arc however many
    /// rows ask.
    fn arcsIndex(self: *Store) !*const std.AutoHashMapUnmanaged(Key, []const Ulid) {
        const g = try self.graphIndex();
        if (g.arcs_of) |*m| return m;
        const ga = g.arena.allocator();
        var lists = std.AutoHashMapUnmanaged(Key, std.ArrayList(Ulid)){};
        defer {
            var vit = lists.valueIterator();
            while (vit.next()) |l| l.deinit(self.gpa);
            lists.deinit(self.gpa);
        }
        var seen = std.AutoHashMapUnmanaged(Key, void){};
        defer seen.deinit(self.gpa);
        var frontier: std.ArrayList(Ulid) = .empty;
        defer frontier.deinit(self.gpa);
        var arcs: std.ArrayList(Ulid) = .empty;
        defer arcs.deinit(self.gpa);
        var ait = g.ins_arc.keyIterator();
        while (ait.next()) |k| try arcs.append(self.gpa, .{ .text = k.* });
        const roots = try self.arcRoots(self.gpa);
        defer self.gpa.free(roots);
        for (roots) |r| if (!g.ins_arc.contains(key(r))) try arcs.append(self.gpa, r);
        for (arcs.items) |arc| {
            seen.clearRetainingCapacity();
            frontier.clearRetainingCapacity();
            try self.arcClosure(g, arc, &seen, &frontier);
            for (frontier.items) |m| {
                const gop = try lists.getOrPut(self.gpa, key(m));
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(self.gpa, arc);
            }
        }
        var out = std.AutoHashMapUnmanaged(Key, []const Ulid){};
        var lit = lists.iterator();
        while (lit.next()) |e| {
            std.sort.pdq(Ulid, e.value_ptr.items, {}, Ulid.lessThan);
            try out.put(ga, e.key_ptr.*, try ga.dupe(Ulid, e.value_ptr.items));
        }
        g.arcs_of = out;
        return &g.arcs_of.?;
    }

    /// Every arc that `task` belongs to (direct `in` membership OR reachability:
    /// `task` is reachable-via-`needs` from a member of the arc). Caller owns
    /// slice, sorted ascending. A lookup in the per-generation `arcsIndex`, so
    /// calling it per row is cheap.
    pub fn arcsOf(self: *Store, alloc: std.mem.Allocator, task: Ulid) ![]Ulid {
        const idx = try self.arcsIndex();
        return alloc.dupe(Ulid, idx.get(key(task)) orelse &.{});
    }

    /// Who holds arc `id` (design.md "Held arcs"): the lease holder of a claimed
    /// arc root, null for anything else. Borrowed from the task.
    pub fn arcHolder(self: *Store, id: Ulid) ?[]const u8 {
        const t = self.tasks.get(key(id)) orelse return null;
        if (t.state != .claimed or !self.isArc(id)) return null;
        return t.holder;
    }

    /// The arcs `task` belongs to (`arcsOf`) that are held, sorted ascending.
    /// A root listed in `if_done` counts as closed, so it holds nothing. Caller
    /// owns the slice.
    pub fn heldArcsOf(self: *Store, alloc: std.mem.Allocator, task: Ulid, if_done: []const Ulid) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        errdefer out.deinit(alloc);
        for ((try self.arcsIndex()).get(key(task)) orelse &.{}) |arc| {
            if (self.arcHolder(arc) != null and !containsUlid(if_done, arc)) try out.append(alloc, arc);
        }
        return out.toOwnedSlice(alloc);
    }

    // -------------------------------------------------------------- arc-as-prereq

    /// True if `id` is an arc: EXPLICITLY DECLARED — an `arcDeclare{declared:
    /// true}` event (`trk arc <id>` / `trk add --arc`, folded into
    /// `declared_arcs`), OR (back-compat, read-only) the deprecated cosmetic
    /// `arc:` slug tag. A `needs` edge whose target is an arc means "needs
    /// the whole arc."
    ///
    /// Arc-ness is NEVER inferred from a bare `in` edge (01KYTFRD7, fixed
    /// 2026-07-30). It used to be: `isArc` returned true for ANY id that
    /// appeared as the `arc` of some `in` edge, with no declaration and no
    /// check — so `trk in <anything> <X>` silently MINTED X as an arc root,
    /// which is exactly how a reversed-argument call (`trk in <arc> <task>`
    /// instead of `<task> <arc>`) turned `<task>` into a spurious arc root
    /// instead of failing loud. `Store.append` now requires `T in X`'s `X` to
    /// already satisfy `isArc` (see there) — declared first, `in` second —
    /// which is also what makes legitimate NESTED-arc authoring (`trk arc P`,
    /// then `trk in A P`) unambiguous: the target was already a real arc
    /// before the edge, not retroactively promoted by it. `trk migrate-arcs`
    /// backfilled a real `arcDeclare` for every arc that existed ONLY via
    /// in-edge inference at the time of the fix, so this narrowing changes
    /// nothing for any arc that existed before it landed — only a brand-new,
    /// never-declared `in` target is affected going forward. The `arc:` tag
    /// path is untouched by this narrowing (a separate, already-migratable
    /// back-compat path with its own `trk migrate-arcs` handling — DEPRECATED,
    /// do not write new `arc:` tags).
    pub fn isArc(self: *Store, id: Ulid) bool {
        if (self.declared_arcs.contains(key(id))) return true;
        if (self.tasks.get(key(id))) |t| {
            for (t.tags.items) |tg| {
                if (std.mem.startsWith(u8, tg, "arc:")) return true;
            }
        }
        return false;
    }

    /// True iff `id` is marked a STANDING arc (`trk arc <id> --standing`): a
    /// goal container that names a perpetual category rather than a
    /// completable goal. Consulted only where it matters — `next` excludes a
    /// standing arc from the ready frontier unconditionally, drained or not,
    /// so it never surfaces as a false "this looks finished, close it?"
    /// prompt. Meaningless (but harmless) on a task for which `isArc` is
    /// false; `trk arc <id> --standing` always declares the arc in the same
    /// act, so that combination should not arise via the CLI.
    pub fn isStanding(self: *Store, id: Ulid) bool {
        return self.standing_arcs.contains(key(id));
    }

    /// Tasks that are ready in every respect EXCEPT that they wait on at least
    /// one still-open decision, paired with how many distinct such decisions are
    /// pending across them (01M2VFV84).
    ///
    /// This is what stops `next`'s decision exclusion from being a silent hole.
    /// The old tag convention was opt-in (`--not-tag`), and a tagged fork still
    /// appeared in a bare `next`; excluding structurally is strictly better only
    /// if the frontier says what it withheld. Caller owns the slice.
    pub fn blockedOnDecisions(self: *Store, alloc: std.mem.Allocator, n_decisions: *usize) ![]Ulid {
        return self.blockedOnDecisionsWith(alloc, n_decisions, .{});
    }

    /// `blockedOnDecisions` under the same `NextOpts` as the frontier it
    /// annotates: the tail must describe THAT frontier (holder's leases
    /// eligible, `if_done` targets met and not themselves listed).
    pub fn blockedOnDecisionsWith(self: *Store, alloc: std.mem.Allocator, n_decisions: *usize, opts: NextOpts) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        errdefer out.deinit(alloc);
        var seen_decisions = std.AutoHashMapUnmanaged(Key, void){};
        defer seen_decisions.deinit(self.gpa);

        var it = self.tasks.iterator();
        while (it.next()) |entry| {
            const t = entry.value_ptr.*;
            if (!opts.eligible(t)) continue;
            if (containsUlid(opts.if_done, t.id)) continue;
            if (self.isDecision(t.id)) continue;
            if (opts.as_holder != null) {
                if (self.isArc(t.id)) continue;
            } else if (self.isArc(t.id) and (self.isStanding(t.id) or !(try self.arcDrainedWith(t.id, opts.if_done)))) continue;

            // Only tasks whose ONLY unmet prereqs are open decisions: a task
            // also waiting on ordinary unfinished work is not withheld BY the
            // decision, and saying so would overstate what a ruling releases.
            var blocked_by_decision = false;
            var blocked_by_other = false;
            for (try self.needsFrom(t.id)) |e| {
                const pre = self.tasks.get(key(e.to)) orelse {
                    blocked_by_other = true;
                    continue;
                };
                if (pre.state.satisfiesPrereq() or containsUlid(opts.if_done, e.to)) continue;
                if (self.isDecision(e.to)) {
                    blocked_by_decision = true;
                    try seen_decisions.put(self.gpa, key(e.to), {});
                } else {
                    blocked_by_other = true;
                }
            }
            if (blocked_by_decision and !blocked_by_other) try out.append(alloc, t.id);
        }
        n_decisions.* = seen_decisions.count();
        const slice = try out.toOwnedSlice(alloc);
        std.sort.pdq(Ulid, slice, {}, Ulid.lessThan);
        return slice;
    }

    /// Why a ruling has no path back to Scott. See `traceRuling`.
    pub const TraceFail = enum {
        /// The ruling carries no `by` — every ruling made before the field
        /// existed. Reported, never an error: old logs stay valid.
        unknown_by,
        /// `by` is neither `scott` nor `rec-bot`.
        unrecognized_by,
        /// A `rec-bot` ruling that cites nothing: a claim with no chain.
        no_cites,
        /// A cite is a task id the store holds neither live nor in the
        /// tombstone index — the chain cannot be walked through it.
        cite_missing,
        /// A cite names a task that is not a RULED decision (open, dropped, or
        /// not a decision at all).
        cite_unruled,
        /// The cites loop back onto a ruling already on the path.
        cycle,
    };

    pub const Trace = union(enum) {
        /// Every leaf is a by-scott ruling or a doc citation.
        traced,
        /// The first failing point of the walk: `at` is the ruling whose own
        /// field or cite broke the chain (may be the queried ruling itself),
        /// `cite` the offending cite string when the failure is about one.
        failed: struct { reason: TraceFail, at: Ulid, cite: ?[]const u8 = null },
    };

    /// A cite that is not a task id: contains `#` (doc#section) or `.` (a doc
    /// path). Task ids are bare ULIDs, so neither character can appear in one.
    pub fn isDocCite(cite: []const u8) bool {
        return std.mem.findAny(u8, cite, "#.") != null;
    }

    /// Does the ruling on `id` trace back to Scott? Follows `cites` from the
    /// ruling until every leaf is a `by: scott` ruling or a doc citation (taken
    /// as given — trk cannot judge a doc). `rec-bot` rulings must cite; a
    /// ruling with no `by` is `unknown_by`, not an error. Caller guarantees
    /// nothing: a non-decision or unruled `id` simply reports `cite_unruled`.
    pub fn traceRuling(self: *Store, id: Ulid) !Trace {
        var path: std.ArrayList(Ulid) = .empty;
        defer path.deinit(self.gpa);
        return self.traceWalk(id, &path);
    }

    fn traceWalk(self: *Store, id: Ulid, path: *std.ArrayList(Ulid)) !Trace {
        // A live task wins; a compacted one is read from its tombstone, which
        // carries the same ruling facts (01M5V39A5). Never consulted for a live id.
        var by: ?[]const u8 = undefined;
        var cites: []const []const u8 = undefined;
        if (self.get(id)) |t| {
            if (!self.isDecision(id) or (t.state != .done and t.state != .archived))
                return .{ .failed = .{ .reason = .cite_unruled, .at = id } };
            by = t.ruled_by;
            cites = t.cites;
        } else if (self.tombstoneFor(id)) |tb| {
            if (!tb.isRuledDecision()) return .{ .failed = .{ .reason = .cite_unruled, .at = id } };
            by = tb.ruled_by;
            cites = tb.cites;
        } else return .{ .failed = .{ .reason = .cite_missing, .at = id } };
        for (path.items) |p| if (p.eql(id)) return .{ .failed = .{ .reason = .cycle, .at = id } };
        const who = by orelse return .{ .failed = .{ .reason = .unknown_by, .at = id } };
        const ruler = model.Ruler.fromToken(who) orelse return .{ .failed = .{ .reason = .unrecognized_by, .at = id } };
        if (ruler == .scott) return .traced;
        if (cites.len == 0) return .{ .failed = .{ .reason = .no_cites, .at = id } };
        try path.append(self.gpa, id);
        defer _ = path.pop();
        // An unrecorded leaf is UNKNOWN, not broken: remember the first, keep
        // walking, and let any genuinely broken link elsewhere win.
        var unknown: ?Trace = null;
        for (cites) |c| {
            if (isDocCite(c)) continue;
            const cid = ulid.parse(c) catch
                return .{ .failed = .{ .reason = .cite_missing, .at = id, .cite = c } };
            const sub = try self.traceWalk(cid, path);
            switch (sub) {
                .traced => {},
                .failed => |f| {
                    // A failure AT the cited task is about the cite from here;
                    // keep the deeper ruling as `at` so the report names where
                    // the chain actually broke.
                    const fail: Trace = .{ .failed = .{ .reason = f.reason, .at = f.at, .cite = f.cite orelse c } };
                    if (f.reason != .unknown_by) return fail;
                    if (unknown == null) unknown = fail;
                },
            }
        }
        return unknown orelse .traced;
    }

    /// Is `id` a declared DECISION — a fork awaiting a ruling?
    ///
    /// True for a RULED decision too: declaration is nature, not lifecycle, the
    /// same way `isArc` stays true for a finished arc. "Pending" is the
    /// conjunction of this and an open state, never this alone.
    pub fn isDecision(self: *Store, id: Ulid) bool {
        return self.declared_decisions.contains(key(id));
    }

    /// Every decision `task` raised, as folded `raises` edges. Caller owns the
    /// slice. Sorted by id so output is stable across runs.
    pub fn raisedBy(self: *Store, alloc: std.mem.Allocator, task: Ulid) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        errdefer out.deinit(alloc);
        for (self.raises_edges.items) |e| {
            if (e.task.eql(task)) try out.append(alloc, e.decision);
        }
        const slice = try out.toOwnedSlice(alloc);
        std.sort.pdq(Ulid, slice, {}, Ulid.lessThan);
        return slice;
    }

    /// Every task that raised `decision` — the reverse of `raisedBy`. Caller
    /// owns the slice.
    pub fn raisersOf(self: *Store, alloc: std.mem.Allocator, decision: Ulid) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        errdefer out.deinit(alloc);
        for (self.raises_edges.items) |e| {
            if (e.decision.eql(decision)) try out.append(alloc, e.task);
        }
        const slice = try out.toOwnedSlice(alloc);
        std.sort.pdq(Ulid, slice, {}, Ulid.lessThan);
        return slice;
    }

    /// Is `id` a STALE decision at `cutoff_ms` (01M5JAXKQT): an open, declared
    /// decision that no live task `needs` (a waiter keeps it live: someone is
    /// blocked on the answer) and whose own newest event and
    /// every raiser's newest event are all strictly older than `cutoff_ms`.
    /// A dropped or archived waiter does not count (nobody is waiting on it).
    /// "Newest event" is the fold's per-task `last_ts` (with the snapshot
    /// watermark), which only SCALAR ops move (add, state, title, body, tag,
    /// priority, ...); an edge event touches neither endpoint. Not stale: not a
    /// decision, not open, any waiter, or any touch at or after the cutoff.
    pub fn decisionStale(self: *Store, alloc: std.mem.Allocator, id: Ulid, cutoff_ms: i64) !bool {
        if (!self.isDecision(id)) return false;
        const d = self.tasks.get(key(id)) orelse return false;
        if (d.state != .open) return false;
        for (self.needs.items) |e| {
            if (!e.to.eql(id)) continue;
            // A dropped/archived waiter is nobody waiting, so the answer does
            // not change when `compact` collects it (and its edge) away.
            const w = self.tasks.get(key(e.from)) orelse continue;
            if (w.state == .dropped or w.state == .archived) continue;
            return false;
        }
        if (@max(d.last_ts, d.watermark) >= cutoff_ms) return false;
        const raisers = try self.raisersOf(alloc, id);
        defer alloc.free(raisers);
        for (raisers) |r| {
            const rt = self.tasks.get(key(r)) orelse continue;
            if (@max(rt.last_ts, rt.watermark) >= cutoff_ms) return false;
        }
        return true;
    }

    /// The arcs that hold `id` by a DIRECT `in` edge (never needs-reachability:
    /// a needs edge to or from an arc does not make it a child). Only targets
    /// that are arcs count. Sorted ascending, deduplicated; caller owns it.
    pub fn arcParents(self: *Store, alloc: std.mem.Allocator, id: Ulid) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        errdefer out.deinit(alloc);
        for (try self.insOfTask(id)) |e| {
            if (!self.isArc(e.arc)) continue;
            if (containsUlid(out.items, e.arc)) continue;
            try out.append(alloc, e.arc);
        }
        std.sort.pdq(Ulid, out.items, {}, Ulid.lessThan);
        return out.toOwnedSlice(alloc);
    }

    /// Every declared arc root id: in `declared_arcs`, or (back-compat)
    /// carries an `arc:` tag — i.e. every id for which `isArc` is true.
    /// Caller owns the slice. Shared by `arcless` and the CLI's arc-section
    /// collector so both use the identical set.
    pub fn arcRoots(self: *Store, alloc: std.mem.Allocator) ![]Ulid {
        var out: std.ArrayList(Ulid) = .empty;
        var it = self.tasks.keyIterator();
        while (it.next()) |k| {
            const id: Ulid = .{ .text = k.* };
            if (self.isArc(id)) try out.append(alloc, id);
        }
        const s = try out.toOwnedSlice(alloc);
        std.sort.pdq(Ulid, s, {}, Ulid.lessThan);
        return s;
    }

    /// Every task belonging to NO arc: not itself an arc root, not a direct
    /// `in` member of one, and not `needs`-reachable from a member of one —
    /// the complement of the union of `membersOf(arc)` over every arc root.
    /// The completeness counterpart to `membersOf`: the terminating condition
    /// for "sort everything into arcs" (`trk list --no-arc`), and what
    /// `render`'s generated header counts as drift. Caller owns the slice.
    pub fn arcless(self: *Store, alloc: std.mem.Allocator) ![]Ulid {
        const roots = try self.arcRoots(self.gpa);
        defer self.gpa.free(roots);

        var in_some = std.AutoHashMapUnmanaged(Key, void){};
        defer in_some.deinit(self.gpa);
        for (roots) |arc| {
            const members = try self.membersOf(self.gpa, arc);
            defer self.gpa.free(members);
            for (members) |m| try in_some.put(self.gpa, key(m), {});
        }

        var out: std.ArrayList(Ulid) = .empty;
        var it = self.tasks.keyIterator();
        while (it.next()) |k| {
            if (!in_some.contains(k.*)) try out.append(self.gpa, .{ .text = k.* });
        }
        const s = try out.toOwnedSlice(self.gpa);
        defer self.gpa.free(s);
        const final = try alloc.alloc(Ulid, s.len);
        @memcpy(final, s);
        std.sort.pdq(Ulid, final, {}, Ulid.lessThan);
        return final;
    }

    /// Drained: no DIRECT member (a task with `in id`), excluding members tagged
    /// `parked` (optional/future stubs), is unsatisfied. Vacuously TRUE for an
    /// arc with no non-parked members — nothing actionable is pending, so the
    /// root should surface for its close-out rather than black-hole.
    ///
    /// Drained is the OBSERVED fact and is never stored (it flaps by design: a
    /// newly filed member un-drains the arc). The root's own `done` is the
    /// completion JUDGMENT: `needs` gates wait on the root's state like any
    /// other prereq; `next` uses drained only to decide when to OFFER the root
    /// (the close-out prompt). See design.md's drained-vs-complete ruling.
    /// Direct members only: a member can't be done while its own `needs` are
    /// open, so "all direct members satisfied" implies their prereqs.
    pub fn arcDrained(self: *Store, id: Ulid) !bool {
        return try self.arcDrainedWith(id, &.{});
    }

    /// `arcDrained` as if every id in `if_done` were closed (`next --if-done`).
    pub fn arcDrainedWith(self: *Store, id: Ulid, if_done: []const Ulid) !bool {
        for (try self.insOfArc(id)) |e| {
            const m = self.tasks.get(key(e.task)) orelse return false; // unknown member → not drained
            if (self.taskHasTag(m, "parked")) continue; // parked stubs don't gate
            if (!m.state.satisfiesPrereq() and !containsUlid(if_done, e.task)) return false;
        }
        return true;
    }

    /// (done, total) over an arc's DIRECT, non-parked members — for display.
    pub fn arcProgress(self: *Store, id: Ulid) !struct { done: usize, total: usize } {
        var d: usize = 0;
        var n: usize = 0;
        for (try self.insOfArc(id)) |e| {
            const m = self.tasks.get(key(e.task)) orelse continue;
            if (self.taskHasTag(m, "parked")) continue;
            n += 1;
            if (m.state.satisfiesPrereq()) d += 1;
        }
        return .{ .done = d, .total = n };
    }

    fn taskHasTag(_: *Store, t: Task, tag: []const u8) bool {
        for (t.tags.items) |tg| {
            if (std.mem.eql(u8, tg, tag)) return true;
        }
        return false;
    }

    // ----------------------------------------------------------------- next

    /// The per-task sort key for `next` / a future list view.
    /// Ordering:
    ///   1. EFFECTIVE priority (`effectiveRanks`): the task's own rank
    ///      (`model.rankOf`: stored `0` = unset ranks at `default_priority`),
    ///      lifted to the strongest rank of any open waiter that `needs` it,
    ///      transitively; lower first.
    ///   2. best (smallest) arc-priority `seq` across all arcs the task is in
    ///      (a task in NO arc gets the sentinel max → orders after arc'd tasks
    ///      OF THE SAME PRIORITY).
    ///   3. id (ULID; stable, time-ascending tiebreak).
    ///
    /// Priority leads and arc-seq breaks its ties (2026-08-19, task 01KZD94QY);
    /// it used to be the reverse, which made priority vestigial — arc-seq is a
    /// task's position WITHIN its arc, not the arc's rank, so priority only ever
    /// separated tasks sharing a seq, and the arcless sentinel buried every
    /// standalone task no matter how extreme its priority (measured: the single
    /// highest-priority task in the Enix backlog sat at row 131 of 211, unseen
    /// under any `--limit`). Because unset now ranks at `default_priority`
    /// rather than at the strongest value, the untouched majority still ties on
    /// key 1 and falls through to arc-seq — so this reorders exactly the tasks
    /// someone deliberately prioritised, and nothing else.
    pub const Ranked = struct {
        id: Ulid,
        best_arc_seq: i64,
        /// The EFFECTIVE rank (`effectiveRanks`), already numeric: own rank
        /// (`model.rankOf`) or the lift an open waiter gives it.
        priority: i32,

        fn less(_: void, x: Ranked, y: Ranked) bool {
            if (x.priority != y.priority) return x.priority < y.priority;
            if (x.best_arc_seq != y.best_arc_seq) return x.best_arc_seq < y.best_arc_seq;
            return x.id.order(y.id) == .lt;
        }
    };

    // ------------------------------------------------- effective priority

    /// A task's rank as ordering sees it once the tasks waiting on it are
    /// counted (01M79YH0G): `rank` is the effective value (lower = stronger),
    /// `lifted_by` names the task whose OWN stored rank produced it, or null
    /// when nothing lifted it and `rank` is its own (unset = `default_priority`,
    /// via `model.rankOf`).
    pub const Effective = struct { rank: i32, lifted_by: ?Ulid = null };

    /// A rank a waiter offers the tasks it `needs`, and the task whose own
    /// stored rank it came from.
    pub const Lift = struct { rank: i32, by: Ulid };

    fn betterLift(cand: Lift, best: ?Lift) bool {
        const b = best orelse return true;
        return cand.rank < b.rank or (cand.rank == b.rank and cand.by.order(b.by) == .lt);
    }

    pub const EffectiveRanks = struct {
        eff: std.AutoHashMapUnmanaged(Key, Effective) = .empty,
        /// What each task offers its prereqs as a waiter; absent = nothing.
        offers: std.AutoHashMapUnmanaged(Key, Lift) = .empty,

        pub fn deinit(self: *EffectiveRanks, gpa: std.mem.Allocator) void {
            self.eff.deinit(gpa);
            self.offers.deinit(gpa);
        }

        /// Unknown ids rank at the default; every live task is present.
        pub fn get(self: *const EffectiveRanks, id: Ulid) Effective {
            return self.eff.get(key(id)) orelse .{ .rank = model.default_priority };
        }

        pub fn offer(self: *const EffectiveRanks, id: Ulid) ?Lift {
            return self.offers.get(key(id));
        }
    };

    /// Open work someone may be waiting on: not yet satisfying a prereq, and a
    /// real task (a GHOST — referenced, never `add`ed — is a husk whose stray
    /// rank must not lift anything).
    fn isLiveWork(t: Task) bool {
        return !t.state.satisfiesPrereq() and t.has_add;
    }

    /// What `d` offers the tasks it `needs`, given the lift `recv` it itself
    /// receives from its own waiters. A SOURCE (live, not an arc root) offers
    /// its own rank or what it receives, whichever is stronger: `open`,
    /// `blocked`, `claimed`, `submitted`, an unruled decision included (open work
    /// someone waits on). Completed tasks and ghosts offer nothing. An ARC ROOT
    /// never offers its OWN rank (it orders arcs; lifting would drag every
    /// prereq of the arc to the arc's rank) but passes on what it RECEIVES from
    /// an outside waiter: its `needs` prereqs genuinely gate the root and so
    /// that waiter. Nothing is ever derived from `in` membership.
    fn offerOf(self: *Store, d: Task, recv: ?Lift) ?Lift {
        if (!isLiveWork(d)) return null;
        if (self.isArc(d.id)) return recv;
        var best: ?Lift = null;
        const own: Lift = .{ .rank = model.rankOf(d.priority), .by = d.id };
        if (betterLift(own, best)) best = own;
        if (recv) |r| if (betterLift(r, best)) {
            best = r;
        };
        return best;
    }

    const RecvFrame = struct { id: Ulid, idx: usize };

    /// Effective priority of every task: `min(own rank, strongest offer from
    /// any waiter)`, transitively over the `needs` DAG (see `offerOf`). A pure
    /// query over the folded graph — computed per call, never stored and never
    /// an event, so parallel worktrees cannot conflict over it and no edit is
    /// ever refused. Completed tasks keep their own rank. Iterative post-order
    /// DFS over the reversed `needs` edges (no recursion: a 50k-deep chain is
    /// legal), O(V+E).
    pub fn effectiveRanks(self: *Store, gpa: std.mem.Allocator) !EffectiveRanks {
        if (builtin.is_test) self.rank_folds += 1;
        var rev: std.AutoHashMapUnmanaged(Key, std.ArrayList(Ulid)) = .empty;
        defer {
            var vit = rev.valueIterator();
            while (vit.next()) |l| l.deinit(gpa);
            rev.deinit(gpa);
        }
        for (self.needs.items) |e| {
            const d = self.tasks.get(key(e.from)) orelse continue;
            if (!self.tasks.contains(key(e.to))) continue;
            if (!isLiveWork(d)) continue;
            const gop = try rev.getOrPut(gpa, key(e.to));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(gpa, e.from);
        }

        // recv(t): the strongest offer among t's waiters.
        var recv: std.AutoHashMapUnmanaged(Key, ?Lift) = .empty;
        defer recv.deinit(gpa);
        var visiting: std.AutoHashMapUnmanaged(Key, void) = .empty;
        defer visiting.deinit(gpa);
        var stack: std.ArrayList(RecvFrame) = .empty;
        defer stack.deinit(gpa);

        var it = self.tasks.keyIterator();
        while (it.next()) |k| {
            if (recv.contains(k.*)) continue;
            try visiting.put(gpa, k.*, {});
            try stack.append(gpa, .{ .id = .{ .text = k.* }, .idx = 0 });
            while (stack.items.len > 0) {
                const top = stack.items[stack.items.len - 1];
                const deps: []const Ulid = if (rev.get(key(top.id))) |l| l.items else &.{};
                if (top.idx < deps.len) {
                    stack.items[stack.items.len - 1].idx += 1;
                    const d = deps[top.idx];
                    // A cycle is rejected on load; this only keeps a
                    // hand-built graph from looping forever.
                    if (recv.contains(key(d)) or visiting.contains(key(d))) continue;
                    try visiting.put(gpa, key(d), {});
                    try stack.append(gpa, .{ .id = d, .idx = 0 });
                    continue;
                }
                var best: ?Lift = null;
                for (deps) |d| {
                    const dr = recv.get(key(d)) orelse continue;
                    const o = self.offerOf(self.tasks.get(key(d)).?, dr) orelse continue;
                    if (betterLift(o, best)) best = o;
                }
                try recv.put(gpa, key(top.id), best);
                _ = visiting.remove(key(top.id));
                _ = stack.pop();
            }
        }

        var out: EffectiveRanks = .{};
        errdefer out.deinit(gpa);
        var tit = self.tasks.iterator();
        while (tit.next()) |entry| {
            const t = entry.value_ptr.*;
            const r = recv.get(entry.key_ptr.*).?;
            const own = model.rankOf(t.priority);
            var e: Effective = .{ .rank = own };
            if (!t.state.satisfiesPrereq()) {
                if (r) |l| if (l.rank < own) {
                    e = .{ .rank = l.rank, .lifted_by = l.by };
                };
            }
            try out.eff.put(gpa, entry.key_ptr.*, e);
            if (self.offerOf(t, r)) |o| try out.offers.put(gpa, entry.key_ptr.*, o);
        }
        return out;
    }

    /// One unfinished prereq outranked by at least one of its waiters:
    /// `waiter` is the STRONGEST (`waiter_rank`, ties to the smaller id) and
    /// `others` counts the further inverting waiters.
    pub const Inversion = struct { prereq: Ulid, waiter: Ulid, waiter_rank: i32, others: usize };

    /// Every unfinished prereq whose STORED rank is weaker than what some
    /// waiter offers (`offerOf`: sources offer their effective rank, arc roots
    /// only what they receive). Empty means no task is lifted at read time; a
    /// nonempty answer is exactly the ranks a hand re-rank must fix. Sorted by
    /// prereq id. Caller owns the slice.
    pub fn inversions(self: *Store, alloc: std.mem.Allocator, eff: *const EffectiveRanks) ![]Inversion {
        const Edge = struct { prereq: Ulid, waiter: Ulid, rank: i32 };
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(self.gpa);
        for (self.needs.items) |e| {
            const p = self.tasks.get(key(e.to)) orelse continue;
            if (!isLiveWork(p)) continue;
            const o = eff.offer(e.from) orelse continue;
            if (o.rank < model.rankOf(p.priority))
                try edges.append(self.gpa, .{ .prereq = e.to, .waiter = e.from, .rank = o.rank });
        }
        const Ord = struct {
            fn lt(_: void, x: Edge, y: Edge) bool {
                const c = x.prereq.order(y.prereq);
                if (c != .eq) return c == .lt;
                if (x.rank != y.rank) return x.rank < y.rank;
                return x.waiter.order(y.waiter) == .lt;
            }
        };
        std.sort.pdq(Edge, edges.items, {}, Ord.lt);
        var out: std.ArrayList(Inversion) = .empty;
        errdefer out.deinit(alloc);
        for (edges.items) |e| {
            if (out.items.len > 0 and out.items[out.items.len - 1].prereq.eql(e.prereq)) {
                out.items[out.items.len - 1].others += 1;
            } else {
                try out.append(alloc, .{ .prereq = e.prereq, .waiter = e.waiter, .waiter_rank = e.rank, .others = 0 });
            }
        }
        return out.toOwnedSlice(alloc);
    }

    /// The ready frontier: every `open` task whose every `needs`-target is
    /// satisfied (state `done`, `dropped` or `archived`), ordered per `Ranked.less`. A task
    /// with no `needs` is trivially ready; a task in no arc still appears
    /// (sorted after arc'd tasks of the SAME priority, by the sentinel). An arc
    /// ROOT is a container —
    /// its work is its members' — so it is additionally held back until the arc
    /// is drained, then surfaces exactly once as the close-out prompt. A `needs`
    /// edge targeting a root gates on the root's own state (the completion
    /// judgment), NOT on drainage — the root is an ordinary prereq here.
    /// Caller owns the slice.
    pub fn next(self: *Store, alloc: std.mem.Allocator) ![]Ulid {
        var eff = try self.effectiveRanks(self.gpa);
        defer eff.deinit(self.gpa);
        return self.nextWith(alloc, &eff);
    }

    /// `next` over effective ranks the caller already computed, so a command
    /// that also prints them computes them once.
    pub fn nextWith(self: *Store, alloc: std.mem.Allocator, eff: *const EffectiveRanks) ![]Ulid {
        return self.nextWithOpts(alloc, eff, .{});
    }

    /// Variations on the frontier that reuse its one readiness rule
    /// (01M5JAXKQT); the default is plain `next`.
    pub const NextOpts = struct {
        /// The lease-holder's view of an arc: tasks CLAIMED by this holder count
        /// as available beside `open` ones, and every arc root (the target's
        /// and nested) is excluded — roots are containers, never work. Needs
        /// `arc`.
        as_holder: ?[]const u8 = null,
        /// The arc whose root `as_holder` excludes (membership is the caller's
        /// filter, exactly as for plain `next --arc`).
        arc: ?Ulid = null,
        /// Hypothetical: these tasks count as met prereqs, and (being treated
        /// as closed) are not themselves in the frontier. Reads only.
        if_done: []const Ulid = &.{},

        /// May `t` be listed by state alone: open, or leased to `as_holder`.
        pub fn eligible(o: NextOpts, t: Task) bool {
            if (t.state.isEligible()) return true;
            const h = o.as_holder orelse return false;
            return t.state == .claimed and t.holder != null and std.mem.eql(u8, t.holder.?, h);
        }
    };

    pub fn nextWithOpts(self: *Store, alloc: std.mem.Allocator, eff: *const EffectiveRanks, opts: NextOpts) ![]Ulid {
        var ranked: std.ArrayList(Ranked) = .empty;
        defer ranked.deinit(self.gpa);

        var it = self.tasks.iterator();
        while (it.next()) |entry| {
            const t = entry.value_ptr.*;
            if (!opts.eligible(t)) continue; // only `open` (or the holder's lease) is eligible
            if (containsUlid(opts.if_done, t.id)) continue; // hypothetically closed

            // A DECISION is a question, not buildable work, so it never enters
            // the ready frontier — the structural replacement for the
            // `--not-tag <decision-tag>` incantation callers used to have to
            // remember (01M2VFV84). Excluded regardless of state, exactly like a
            // standing arc: a ruled decision must not surface either.
            //
            // Exclusion alone would be a REGRESSION, not a fix: a decision that
            // blocks work via `needs` would make the frontier go empty with
            // nothing explaining why. `Cli.cmdNext` therefore reports what was
            // withheld and why — see `pendingDecisionsBlocking`.
            if (self.isDecision(t.id)) continue;

            if (opts.as_holder != null) {
                // The holder's frontier is WORK: no root, target or nested.
                if (self.isArc(t.id)) continue;
                if (opts.arc) |target| if (target.eql(t.id)) continue;
            } else if (self.isArc(t.id)) {
                // A standing arc (a perpetual category, not a completable goal)
                // NEVER surfaces here, drained or not — offering it as the
                // close-out prompt would assert a completion that never
                // happens (see `isStanding`).
                if (self.isStanding(t.id)) continue;
                // An undrained arc root is never handed out (do the members first).
                if (!(try self.arcDrainedWith(t.id, opts.if_done))) continue;
            }

            // Every prereq must be satisfied.
            var ready = true;
            for (try self.needsFrom(t.id)) |e| {
                const pre = self.tasks.get(key(e.to)) orelse {
                    // A placeholder prereq we never learned the state of: treat
                    // as not-satisfied (default state `open` blocks) — it's
                    // conservatively NOT ready. (Placeholders default to .open.)
                    ready = false;
                    break;
                };
                if (!pre.state.satisfiesPrereq() and !containsUlid(opts.if_done, e.to)) {
                    ready = false;
                    break;
                }
            }
            if (!ready) continue;

            // Best arc-priority across this task's arcs.
            var best: i64 = std.math.maxInt(i64); // sentinel: arc-less sorts last
            // Every `in` edge of this task is one of its arcs' membership edges
            // (an arc reached only through `needs` has none), so the direct
            // edges are exactly what the arc-by-arc scan matched.
            for (try self.insOfTask(t.id)) |e| {
                if (e.seq < best) best = e.seq;
            }
            try ranked.append(self.gpa, .{
                .id = t.id,
                .best_arc_seq = best,
                .priority = eff.get(t.id).rank,
            });
        }

        std.sort.pdq(Ranked, ranked.items, {}, Ranked.less);
        const out = try alloc.alloc(Ulid, ranked.items.len);
        for (ranked.items, 0..) |r, i| out[i] = r.id;
        return out;
    }
};

fn containsUlid(set: []const Ulid, id: Ulid) bool {
    for (set) |x| if (x.eql(id)) return true;
    return false;
}
