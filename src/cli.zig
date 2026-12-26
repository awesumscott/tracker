// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `trk` CLI core — argument parsing, prefix resolution, the `next`/`list`
//! output formatting, and the two human projections (`render` markdown +
//! `tree` ASCII hierarchy). Wires the verbs onto the Wave-1 `Store` API; no
//! store *semantics* live here (writes go through `Store.append`).
//!
//! Design notes:
//!   - Output is written into a caller-owned `*std.ArrayList(u8)` (the `out`
//!     field), never directly to a TTY. main.zig flushes it to stdout; tests
//!     assert against it. This keeps the CLI writer-parameterized and
//!     cross-compile-clean (no POSIX TTY assumptions).
//!   - User errors surface as `CliError` + a clean message appended to `out`
//!     (main maps that to a non-zero exit). No Zig stack traces on bad input.
//!   - ID ergonomics: every id argument accepts a unique ULID *prefix*
//!     (git-short-hash style). All human output uses short ids, but a short
//!     id is NOT always dynamically computed: a task minted after short-id
//!     freezing landed (or migrated via `trk migrate-shorts`) carries a
//!     PERSISTED `short` that `shortId` returns verbatim, stable forever —
//!     it never changes on add, archive, or compact. A task with no
//!     persisted short falls back to the legacy behavior: the shortest
//!     CURRENTLY-unambiguous prefix (min `min_short`), which moves as the
//!     live id set moves. See design.md "short-id stability".

const std = @import("std");
const builtin = @import("builtin");
const tracker = @import("tracker");
const ulid = tracker.ulid;

const Store = tracker.Store;
const Ulid = tracker.Ulid;
const State = tracker.State;
const Task = tracker.Task;
const model = tracker.model;
const codec = tracker.json_codec;
const Io = std.Io;

/// Minimum length of a DYNAMICALLY-computed short id — the legacy/back-compat
/// path for a task with no persisted `short` (git uses 7; ULIDs are denser,
/// but a short floor keeps them recognizable). This value governs ONLY the
/// fallback computation; it is intentionally left at its historical value —
/// existing un-migrated ids are never retroactively re-lengthened.
pub const min_short = 6;

/// Floor for a NEWLY MINTED task's short id (`Cli.mintShortId`), frozen
/// forever into `Task.short` at mint time. Higher than the legacy
/// `min_short` floor: 9 matches the dominant historical id length in
/// practice, so a fresh mint less often needs extending past the floor —
/// and because a frozen short is never recomputed, a longer floor pays off
/// once instead of on every future collision check.
pub const min_short_mint = 9;

/// User-facing errors. Each is reported as a clean one-line message; the caller
/// (main) maps any `CliError` to an `ExitCode` via `exitCodeFor`. `error.DependencyCycle`
/// from the store is folded in here too.
pub const CliError = error{
    /// A string headed for the log (title, body, tag, holder, doc path, ruling,
    /// cite) is not valid UTF-8; one such byte on disk would make the store
    /// unloadable. Raised by `json_codec.encode` before any line is written.
    InvalidUtf8,
    UsageError,
    UnknownCommand,
    MissingArgument,
    UnknownFlag,
    BadId,
    AmbiguousId,
    NoSuchId,
    BadState,
    BadNumber,
    DependencyCycle,
    /// A mutating verb was rejected because `read_only` is set (mirrors the
    /// `TRK_READONLY` env var main.zig checks).
    ReadOnly,
    /// `trk add` landed a task in no arc (neither `--in` nor `--arc`) while
    /// `.tracker/config.json`'s `add.arcless` is `"error"`.
    NoArc,
    /// `trk in <task> <arc>` (or `trk add --in <arc>`) named an `<arc>` that
    /// is not a declared arc — see `Store.isArc`/`Store.append`'s doc
    /// comments for why this is no longer inferred from the edge itself.
    UndeclaredArc,
    /// `trk state <id> claimed` on a task that is not `open` (see
    /// `State.claimRefusal`); a hint naming the likely intent is already in `out`.
    ClaimRequiresOpen,
    /// `trk state <id> claimed` on a member of an arc another holder holds
    /// (design.md "Held arcs"); the arc and its holder are named in `out`.
    ArcHeld,
    /// `trk state <id> claimed` without `--holder`; the hint names `submitted`.
    HolderRequired,
    /// `trk state <id> claimed|submitted` on a declared decision — a question
    /// is not work. See `store.StoreError.DecisionNotWork`.
    DecisionNotWork,
    /// A task may not be both an arc root and a decision (either direction).
    DecisionNotArc,
    /// `trk release <id> --holder <h>` where someone other than `<h>` holds it.
    LeaseHolderMismatch,
    /// `trk stale` could not run or was refused by `git log` (not a git repo,
    /// `git` missing from PATH, non-zero exit). A clean message is already
    /// appended to `out` before this is returned.
    GitLogFailed,
    /// A stdin read (`--body -`, `show --ids -`) failed at the OS level. The
    /// message is in `out`; trk could not operate, so exit 3 (`exitCodeFor`).
    StdinReadFailed,
    /// `trk show <id>` resolved the id in the TOMBSTONE index rather than the
    /// live store: the task existed and `compact` physically GC'd it
    /// (01M2M2K1J). NOT a failure to find the id — the opposite: the record is
    /// already printed to `out`. It is a distinct error, and main.zig maps it to
    /// its own exit code 2, because the answers `show` can give are different
    /// facts and a caller that branches on the exit status must be able to
    /// tell them apart: 0 = live, 2 = compacted, 1 = no such id, 3 = trk broke. Folding
    /// this into 0 would tell `dangling-tracker-id-lint.sh` a graduated id is
    /// live; folding it into 1 would put it back where it started.
    CompactedId,
    /// `trk tombstones --verify` found at least one id in `.tracker/log.jsonl`'s
    /// full git history that is neither live nor entombed — the tombstone
    /// index is INCOMPLETE. The offending ids are already listed in `out`
    /// before this is returned; exit 1 (`ExitCode.request`: a check result).
    TombstoneIndexIncomplete,
    /// `trk stale-rulings` found at least one open/blocked/claimed task whose
    /// own most recent `setBody` does not postdate the ruling of a decision it
    /// `raises` (01M31D03S). The offending raisers are already listed in `out`
    /// before this is returned; exit 1, same shape as
    /// `TombstoneIndexIncomplete`.
    StaleRulings,
    /// `trk lost-appends` found at least one body append a later whole-body
    /// write discarded (01M32AHNQ). Listed in `out` before this is returned;
    /// exit 1, same shape as `StaleRulings`.
    LostAppends,
    /// `trk provenance` reported at least one ruling with no path back to
    /// Scott. Listed in `out` before this is returned; main.zig exits 1, same
    /// shape as `StaleRulings`.
    UntracedRulings,
    /// `trk lint` found at least one stored priority inversion (01M79YH0G).
    /// Listed in `out` before this is returned; exit 1, same shape as
    /// `StaleRulings`.
    PriorityInversions,
    /// `trk compact` refused: the post-compact verify (`Store.compact`) found
    /// the rewritten store would fold differently, and restored the pre-compact
    /// files. Declared here, though the store raises it, because cmdCompact
    /// prints its clean report; it is still exit 3 — compact's own rewrite
    /// failing is trk not operating, not a verdict on the request.
    CompactVerifyFailed,
    /// A write found `log.jsonl` changed underneath this process in a way it
    /// cannot fold safely (`store.Error.LogChanged`); the clean message is in
    /// `out` and nothing was written. Exit 3: rerun the command.
    LogChanged,
    /// A write needs a file lock the filesystem cannot give (`\\wsl$`, a
    /// lockless NFS); the clean message is in `out`, nothing was written.
    /// Exit 3: run trk where the files live.
    LocksUnsupported,
    /// Windows refused a file lock for lack of resources (`store.Error.
    /// LockResourcesExhausted`); the clean message is in `out`. Exit 3: retry.
    LockResourcesExhausted,
};

/// State of the stdin pre-read (`Cli.stdin_pre`).
const StdinPre = union(enum) {
    none,
    /// Read before the session opened; `bodyArg` takes it once.
    ready: std.ArrayList(u8),
    /// Consumed: a later `-` sees an empty stdin.
    taken,
    failed,
};

/// Printed when Windows ran out of file-lock resources (INSUFFICIENT_RESOURCES):
/// transient, so retrying is the advice.
pub const lock_resources_message = "trk: the OS is out of file-lock resources (INSUFFICIENT_RESOURCES), so trk cannot lock the store: nothing was done; free locks or retry\n";

/// The process exit-status contract (`trk` binary; main.zig returns these).
/// Callers branch on the code, never on stderr text.
pub const ExitCode = enum(u8) {
    /// Answered; success.
    ok = 0,
    /// The request was wrong, or a check verb found something to report:
    /// every `CliError` except `CompactedId` and the `unavailable_errors`.
    request = 1,
    /// `trk show <id>` resolved the id in the tombstone index (`CompactedId`).
    compacted = 2,
    /// trk could not operate: the store failed to load, or an unexpected
    /// non-CLI error (OOM, IO), or one of `unavailable_errors` (the VCS tool
    /// unusable, compact's self-verify catching its own rewrite, the log
    /// changed under a write, no file locks, stdin unreadable).
    unavailable = 3,
};

/// CLI errors with a clean message that are still trk failing, not the
/// request: the single list `exitCodeFor` maps to `ExitCode.unavailable` and
/// the doc above refers to.
pub const unavailable_errors = [_]anyerror{
    error.GitLogFailed,
    error.CompactVerifyFailed,
    error.LogChanged,
    error.LocksUnsupported,
    error.LockResourcesExhausted,
    error.StdinReadFailed,
};

/// True iff `err` is a member of `CliError`. Derived from the declared set, so
/// a newly added CLI error lands in `.request` without a second list to edit.
fn isCliError(err: anyerror) bool {
    inline for (@typeInfo(CliError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

/// Map an error from `Cli.run` to its exit code. Pure, so cli_test can pin it.
pub fn exitCodeFor(err: anyerror) ExitCode {
    if (err == error.CompactedId) return .compacted;
    for (unavailable_errors) |e| if (err == e) return .unavailable;
    return if (isCliError(err)) .request else .unavailable;
}

/// True iff `err` is a CLI error, whose clean message is already in `out`
/// (so main must not add a terse stderr note for it).
pub fn hasCleanMessage(err: anyerror) bool {
    return isCliError(err);
}

/// The store's write path surfaces a broad fs error set (append/atomicWrite).
/// We union it in rather than re-listing it so it stays correct if the store's
/// I/O surface changes.
const StoreWriteError = @typeInfo(@typeInfo(@TypeOf(Store.append)).@"fn".return_type.?).error_union.error_set;
const StoreCompactError = @typeInfo(@typeInfo(@TypeOf(Store.compact)).@"fn".return_type.?).error_union.error_set;

pub const Error = CliError || std.mem.Allocator.Error || error{WriteFailed} ||
    StoreWriteError || StoreCompactError || std.Io.Dir.WriteFileError;

/// Append one warning line per thing `Store.load` tolerated but a human should
/// see — a malformed config, each self-wait cycle, ghost, withheld stale event
/// and unknown op. Shared by the CLI (flushed to stderr) and the MCP server
/// (returned with the tool result), so neither can report less than the other.
pub fn appendLoadWarnings(gpa: std.mem.Allocator, store: *const Store, w: *std.ArrayList(u8)) !void {
    if (store.reads_unlocked)
        try w.print(gpa, "trk: warning: no file locks on this filesystem: {s}/{s} read unlocked (a write in progress may show partly applied); writes refused\n", .{ tracker.store.tracker_subdir, tracker.store.log_name });
    // Best-effort config is non-fatal: warn but proceed on a malformed file.
    if (store.config_malformed)
        try w.print(gpa, "trk: warning: {s}/{s} is malformed — using default config\n", .{ tracker.store.tracker_subdir, tracker.store.config_name });
    if (store.config_unreadable)
        try w.print(gpa, "trk: warning: {s}/{s} could not be read — using default config\n", .{ tracker.store.tracker_subdir, tracker.store.config_name });
    if (store.tombstones_unreadable)
        try w.print(gpa, "trk: warning: {s}/{s} could not be read — compacted ids will not resolve\n", .{ tracker.store.tracker_subdir, tracker.store.tombstones_name });
    for (store.config.views_ignored) |v|
        try w.print(gpa, "trk: warning: {s}/{s}: {s} is malformed (views.<name> is an object of `tags` / `not_tags` string arrays) — ignoring it\n", .{ tracker.store.tracker_subdir, tracker.store.config_name, v });
    if (store.config_stale_require_gate)
        try w.print(gpa, "trk: warning: {s}/{s} sets archive.require_gate, which no longer exists and is ignored; remove it with `trk config unset archive.require_gate`\n", .{ tracker.store.tracker_subdir, tracker.store.config_name });
    // Every self-wait cycle already baked into the log (mediated by `in` arc
    // membership — see Store.load's doc comment) is likewise non-fatal: warn
    // on EACH one but keep going, since refusing to load would brick the
    // repo. Looping (not just the first) matters: a log can carry more than
    // one independent stuck pair, and reporting only one would leave every
    // other cycled task exactly as silently invisible as the bug this
    // warning exists to kill.
    for (store.self_wait_cycles.items) |p|
        try w.print(
            gpa,
            "trk: warning: {s} and {s} form a self-wait cycle across needs + arc-membership edges — " ++
                "neither can ever complete while depending on the other; fix with `trk undep` or by " ++
                "re-parenting the membership (`trk in`)\n",
            .{ &p.from.text, &p.to.text },
        );
    // Every log line whose `op` this binary doesn't recognize is likewise
    // non-fatal: warn on EACH one but keep going (see Store.load's doc
    // comment / skipped_unknown_ops — a single new-op line must not brick
    // reads on a not-yet-updated binary). Looping, not just the first, for
    // the same reason as the self-wait loop above.
    // Every ghost task (an id the fold materialized with no `add` behind it) is
    // likewise non-fatal at load: warn on EACH one and keep going, so the data
    // that IS there stays readable. Looping, not just the first, for the same
    // reason as the loops above. This fires on EVERY command, which is why
    // `compact` needs no refusal of its own — it GCs the ghost and spools its
    // lines to .tracker/quarantine.jsonl, reporting what it took out.
    for (store.ghost_tasks.items) |id|
        try w.print(
            gpa,
            "trk: warning: {s} has no `add` event anywhere in the fold — its title/tags/arcs " ++
                "are missing, not empty (a union-merge that outlived a compact). It is not a real " ++
                "task; `trk compact` will GC it and quarantine its log lines\n",
            .{&id.text},
        );
    // Every task whose late-merged events were withheld as provably stale. Not
    // fatal, and never a silent drop: the events are still in the log, so a
    // change that really was wanted can be re-applied deliberately.
    for (store.superseded.items) |sd|
        try w.print(
            gpa,
            "trk: warning: {s}: {d} log event(s) predate the snapshot's value for this task and were " ++
                "NOT applied (a pre-compact event union-merged back in). The snapshot's newer state " ++
                "stands; re-apply deliberately if the change is real\n",
            .{ &sd.id.text, sd.events },
        );
    // A conflicting `tombstone-amend` (two different rulers for one compacted
    // decision): the earliest wins, and the loser is named rather than dropped.
    for (store.amend_conflicts.items) |c|
        try w.print(
            gpa,
            "trk: warning: {s}: conflicting tombstone-amend records — kept ruled_by={s} (earliest), ignored ruled_by={s}. " ++
                "If the kept one is wrong, delete its `\"op\":\"tombstone-amend\"` line for this id from " ++
                ".tracker/tombstones.jsonl (then the other applies); if it is right, delete the ignored line\n",
            .{ &c.id.text, c.kept, c.dropped },
        );
    for (store.bad_shorts.items) |b|
        try w.print(
            gpa,
            "trk: warning: {s}: ignoring the persisted short id \"{s}\" (it must be 1-{d} characters and a prefix of the id); showing the computed short instead\n",
            .{ &b.id.text, b.short, ulid.len },
        );
    for (store.skipped_unknown_ops.items) |s|
        try w.print(
            gpa,
            "trk: warning: skipped a log line with unrecognized op \"{s}\" — this binary may be older " ++
                "than the log; install the latest `trk` to see its effect\n",
            .{s.op},
        );
}

/// One MCP tool parameter, and how it becomes CLI argv (`mcp.zig` builds the
/// argv and hands it to `Cli.dispatch` — the same code path the CLI verb runs).
pub const Param = struct {
    name: []const u8,
    kind: Kind,
    /// `null` = positional, filled in declaration order. Otherwise the flag the
    /// value is passed with (repeated per element for `string_list`; present
    /// or absent for `boolean`).
    flag: ?[]const u8 = null,
    required: bool = false,
    /// The allowed values of a `choice`.
    choices: []const []const u8 = &.{},
    desc: []const u8,

    pub const Kind = enum {
        string,
        integer,
        boolean,
        string_list,
        choice,
        /// `{direction: "append"|"replace", text}` -> `--append-body <text>` /
        /// `--replace-body <text>`. An object with both fields required, so a
        /// body edit cannot be issued without naming its direction.
        body_edit,
    };
};

/// One MCP tool: a verb (plus fixed leading args — a subcommand, or `--json`
/// for the structured read output) and its parameters. Whether it writes is not
/// declared here; it derives from the verb (`Cli.isMutating`).
pub const Tool = struct {
    name: []const u8,
    argv: []const []const u8 = &.{},
    params: []const Param = &.{},
};

pub const Cli = struct {
    gpa: std.mem.Allocator,
    io: Io,
    store: *Store,
    /// Where `dir`-relative `--out` paths are written. Borrowed.
    dir: Io.Dir,
    /// Accumulated stdout-bound output. Caller owns it.
    out: *std.ArrayList(u8),
    /// Accumulated stderr-bound output (currently: the `trk add` arc-less
    /// warning). Kept separate from `out` because `out` is scriptable
    /// (`ID=$(trk add "x")`) and must never carry a warning line. main.zig
    /// flushes this to real stderr; tests assert against it directly. Caller
    /// owns it.
    warn: *std.ArrayList(u8),
    /// When true, every mutating verb (see `isMutating` below) refuses
    /// with `error.ReadOnly` before dispatch; read verbs are unaffected.
    /// main.zig sets this from the `TRK_READONLY` env var; tests can set it
    /// directly on a `Cli` built over a `Fixture`.
    read_only: bool = false,
    /// TEST-ONLY: run mutating verbs WITHOUT a write session, as a library-style
    /// caller would, so the per-append refusal path stays reachable by a test.
    no_session: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    /// `-` body arguments read stdin BEFORE the write session opens (the lock
    /// must not be held while a slow producer feeds a pipe, nor can a reader
    /// ever be allowed to wait on it): the bytes wait here for `bodyArg`.
    stdin_pre: StdinPre = .none,
    /// TEST-ONLY: called by the stdin pre-read just before it blocks on the
    /// producer, so a test can wait for "the verb is now reading" instead of
    /// sleeping (comptime-gone in a real build).
    test_before_stdin_read: if (builtin.is_test) ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } else void =
        if (builtin.is_test) null else {},
    /// Effective priorities for the verb in flight (`Store.effectiveRanks`),
    /// set by `next`/`list`/`show` around their rows and null otherwise. Row
    /// emitters read it through `effOf`; null falls back to the stored rank.
    eff: ?Store.EffectiveRanks = null,
    /// The source `--body -` reads from. `null` = no stdin was wired, and
    /// `--body -` then REFUSES rather than storing a literal "-" (which is what
    /// it silently did before 01M0EM10X — an agent lost a multi-paragraph body
    /// to it and only noticed by re-reading). main.zig wires real stdin; tests
    /// wire a temp file, so the same read path is exercised either way.
    stdin: ?Io.File = null,
    /// When false, a body value of `-` is the literal text "-", never a stdin
    /// read. The MCP front end clears it: its body arrives as a typed string.
    body_dash_reads_stdin: bool = true,
    /// The verb `dispatch` is currently running. Set there and nowhere else,
    /// purely so `unknownFlag` can name the verb and search ITS flag vocabulary
    /// for a near-miss without threading a flag list through fourteen parse
    /// loops. Null when a `cmdX` is called directly (never in production —
    /// `main.zig` and `mcp.zig` both go through `run`/`dispatch`); the
    /// diagnostic then simply drops the verb-specific half rather than guessing.
    current_verb: ?*const Verb = null,

    fn print(self: *Cli, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(self.gpa, fmt, args);
    }

    fn write(self: *Cli, s: []const u8) !void {
        try self.out.appendSlice(self.gpa, s);
    }

    /// All of stdin, for `flag -` (a body flag, or `show --ids -`). No stdin
    /// wired is a usage error (`hint` says how to supply one); a failed read is
    /// `error.StdinReadFailed` — trk could not operate, exit 3, not a mistake in
    /// the request. Caller owns the buffer.
    fn readStdinAll(self: *Cli, flag: []const u8, hint: []const u8) Error!std.ArrayList(u8) {
        const f = self.stdin orelse {
            try self.print("trk: {s} -: no stdin to read ({s})\n", .{ flag, hint });
            return error.UsageError;
        };
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.gpa);
        switch (self.stdin_pre) {
            .ready => |pre| {
                // Pre-read before the session opened; consumed once, like the
                // stream itself (a second `-` then sees an empty stdin).
                buf = pre;
                self.stdin_pre = .taken;
            },
            .taken => {},
            .failed => {
                try self.print("trk: {s} -: could not read stdin\n", .{flag});
                return error.StdinReadFailed;
            },
            .none => self.readStdinInto(f, &buf) catch |e| switch (e) {
                error.ReadFailed => {
                    try self.print("trk: {s} -: could not read stdin\n", .{flag});
                    return error.StdinReadFailed;
                },
                error.OutOfMemory => return error.OutOfMemory,
            },
        }
        return buf;
    }

    /// Resolve a body-flag value: a literal `-` means "read the whole of stdin",
    /// the conventional meaning everywhere else. Returns gpa-owned bytes the
    /// caller must free (the store re-dups into its arena on append), or the
    /// argument itself borrowed unchanged — `owned` says which. `flag` is the
    /// spelling the caller used (`--body` on `add`, `--replace-body` /
    /// `--append-body` on `edit`) so every diagnostic below names the flag that
    /// was actually typed.
    ///
    /// Exactly ONE trailing `\r\n` (else `\n`) is trimmed, because `trk show <id> --body`
    /// always appends one: `trk show <id> --body | trk edit <id>
    /// --replace-body -` is then byte-stable, and stable on every later round trip.
    /// CRLF stdin is therefore trimmed as a unit, which means a body ending in a
    /// lone `\r` does NOT round-trip (its `\r` goes with the trimmed CRLF).
    fn bodyArg(self: *Cli, flag: []const u8, arg: []const u8) Error!struct { text: []const u8, owned: bool } {
        if (!self.body_dash_reads_stdin or !std.mem.eql(u8, arg, "-")) return .{ .text = arg, .owned = false };
        var buf = try self.readStdinAll(flag, "pipe one in, e.g. `trk show <id> --body | trk edit <id> --replace-body -`");
        errdefer buf.deinit(self.gpa);
        // Nothing on stdin is refused, not applied. Clearing a body is a real
        // operation, but `--replace-body ""` already says so explicitly; an EMPTY
        // read here is far more often a pipe that never ran (a failed upstream
        // command, a forgotten redirect), and applying it would wipe the body
        // exactly the way this flag's old literal-"-" behavior did.
        if (buf.items.len == 0) {
            // No explicit deinit — the `errdefer` above frees `buf` on this
            // return path (doing both is a double free).
            try self.print("trk: {s} -: stdin was empty — refusing to write an empty body " ++
                "(use `{s} \"\"` if that is what you meant)\n", .{ flag, flag });
            return error.UsageError;
        }
        // Exactly one trailing "\r\n" if present, else exactly one "\n": a body
        // may legitimately end in blank lines, and CRLF stdin from Windows tools
        // is common. `show --body` always appends exactly one `\n`.
        if (buf.items.len != 0 and buf.items[buf.items.len - 1] == '\n') {
            buf.items.len -= 1;
            if (buf.items.len != 0 and buf.items[buf.items.len - 1] == '\r') buf.items.len -= 1;
        }
        return .{ .text = try buf.toOwnedSlice(self.gpa), .owned = true };
    }

    fn readStdinInto(self: *Cli, f: Io.File, buf: *std.ArrayList(u8)) error{ ReadFailed, OutOfMemory }!void {
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = f.readStreaming(self.io, &.{&chunk}) catch |e| switch (e) {
                error.EndOfStream => return,
                else => return error.ReadFailed,
            };
            if (n == 0) return;
            try buf.appendSlice(self.gpa, chunk[0..n]);
        }
    }

    /// True iff `rest[at]` is `rule`'s ruling: the second positional (bare
    /// argument), counting past the values of `rule`'s own flags.
    fn ruleRulingIs(rest: []const []const u8, at: usize) bool {
        var bare: usize = 0;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--by") or std.mem.eql(u8, a, "--cites")) {
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, a, "--")) continue;
            if (i == at) return bare == 1;
            bare += 1;
        }
        return false;
    }

    /// True iff `rest` hands a body argument to stdin (`--body -`,
    /// `--replace-body -`, `--append-body -`, or `rule <id> -`).
    fn wantsStdin(v: *const Verb, rest: []const []const u8) bool {
        for (rest, 0..) |a, i| {
            if (!std.mem.eql(u8, a, "-")) continue;
            // `rule <id> <ruling>`: the ruling is the second bare argument.
            if (std.mem.eql(u8, v.name, "rule") and ruleRulingIs(rest, i)) return true;
            if (i > 0 and (std.mem.eql(u8, rest[i - 1], "--body") or
                std.mem.eql(u8, rest[i - 1], "--replace-body") or
                std.mem.eql(u8, rest[i - 1], "--append-body"))) return true;
        }
        return false;
    }

    /// Free an unconsumed pre-read and reset to `.none`.
    fn clearStdinPre(self: *Cli) void {
        if (self.stdin_pre == .ready) self.stdin_pre.ready.deinit(self.gpa);
        self.stdin_pre = .none;
    }

    /// Free what the Cli itself owns (a pre-read nothing consumed). Every
    /// caller that builds a `Cli` calls this once when done with it.
    pub fn deinit(self: *Cli) void {
        self.clearStdinPre();
    }

    /// Read stdin to the end into `stdin_pre` (if the verb wants it), BEFORE
    /// the write session opens.
    fn preReadStdin(self: *Cli, v: *const Verb, rest: []const []const u8) void {
        self.clearStdinPre();
        if (!self.body_dash_reads_stdin or !wantsStdin(v, rest)) return;
        const f = self.stdin orelse return;
        if (builtin.is_test) if (self.test_before_stdin_read) |h| h.run(h.ctx);
        var buf: std.ArrayList(u8) = .empty;
        self.readStdinInto(f, &buf) catch {
            buf.deinit(self.gpa);
            self.stdin_pre = .failed;
            return;
        };
        self.stdin_pre = .{ .ready = buf };
    }

    /// Append `s` as a JSON string literal (quotes + minimal escaping). Used by
    /// the `--json` output of `list`/`next` so titles/tags with quotes, newlines,
    /// or control chars stay valid JSON.
    fn writeJsonString(self: *Cli, s: []const u8) !void {
        try codec.writeJsonString(self.out, self.gpa, s);
    }

    /// Every key a `list`/`next` `--json` row can carry, live rows and the
    /// `"compacted":true` tombstone rows, plus the virtual `rank` — the vocabulary
    /// `--fields` validates against on those two verbs. A test pins it to the
    /// emitters' actual output both ways, so a key added to
    /// `appendTaskJson`/`tombstoneJsonOpen` without an entry here fails.
    pub const row_keys = [_][]const u8{
        "compacted", "id",      "short",    "title",              "was",          "body",
        "body_len",  "state",   "priority", "effective_priority", "lifted_by",    "lifted_by_short",
        "decision",  "arc",     "holder",   "lease_ts",           "seq",          "tags",
        "ruled_by",  "cites",   "raises",   "raised_by",          "prereqs",      "dependents",
        "arcs",      "docrefs", "snippets", "src",                "collected_ts", "rank",
    };

    /// What only `show` rows carry (list/next never emit these, so they are not
    /// valid `--fields` there): the per-id resolution of a multi-id call and the
    /// body slices' extras.
    pub const show_only_keys = [_][]const u8{
        "body_elided", "body_match", "query", "resolution", "candidates", "candidates_total",
    };

    /// `show`'s `--fields` vocabulary: everything a list row can carry plus the above.
    pub const show_keys = row_keys ++ show_only_keys;

    /// `a, b, c` for help/schema text, built at comptime from the same arrays
    /// the validator reads.
    fn joinNames(comptime names: []const []const u8) []const u8 {
        comptime {
            var out: []const u8 = "";
            for (names, 0..) |n, i| out = out ++ (if (i == 0) "" else ", ") ++ n;
            return out;
        }
    }

    /// `--fields k,k` (repeatable): fold into `out`, refusing an unknown key by
    /// listing the valid ones.
    fn parseFields(self: *Cli, out: *std.ArrayList([]const u8), val: []const u8, vocab: []const []const u8) Error!void {
        var it = std.mem.splitScalar(u8, val, ',');
        while (it.next()) |raw| {
            const v = std.mem.trim(u8, raw, " ");
            const known = for (vocab) |k| {
                if (std.mem.eql(u8, k, v)) break true;
            } else false;
            if (!known) {
                try self.print("trk: --fields: '{s}' is not a row key; valid: ", .{v});
                for (vocab, 0..) |k, n| try self.print("{s}{s}", .{ if (n == 0) "" else ", ", k });
                try self.write("\n");
                return error.UsageError;
            }
            try out.append(self.gpa, v);
        }
    }

    /// `--fields` shapes `--json` rows only.
    fn checkFields(self: *Cli, fields: []const []const u8, json: bool, count_flag: ?[]const u8) Error!void {
        if (fields.len == 0) return;
        if (!json) {
            try self.write("trk: --fields shapes --json rows; add --json\n");
            return error.UsageError;
        }
        if (count_flag) |cf| {
            try self.print("trk: --fields and {s} are mutually exclusive ({s} does not print rows)\n", .{ cf, cf });
            return error.UsageError;
        }
    }

    /// `appendTaskJson`, narrowed to `fields` when any were given.
    fn appendRowSel(self: *Cli, id: Ulid, arc_id: ?Ulid, with_body: bool, snips: ?[]const Snip, fields: []const []const u8) !void {
        const mark = self.out.items.len;
        try self.appendTaskJson(id, arc_id, with_body, snips);
        if (fields.len != 0) {
            var rb: [16]u8 = undefined;
            try self.projectRow(mark, fields, if (fieldsWant(fields, "rank")) try self.rankText(id, &rb) else null);
        }
    }

    /// Rewrite the one JSON object at `out[mark..]` to carry only `fields` (and
    /// `compacted`, always, so a tombstone row stays distinguishable), keeping
    /// the emitter's own key order and each value's bytes untouched. The row is
    /// our own deterministic emit, so a flat scan of top-level `"key":value`
    /// pairs (balanced brackets, string-aware) is exact.
    fn projectRow(self: *Cli, mark: usize, fields: []const []const u8, rank: ?[]const u8) !void {
        const row = try self.gpa.dupe(u8, self.out.items[mark..]);
        defer self.gpa.free(row);
        self.out.shrinkRetainingCapacity(mark);
        try self.write("{");
        var first = true;
        var pos: usize = 1;
        while (pos < row.len and row[pos] != '}') {
            if (row[pos] == ',') pos += 1;
            const kend = std.mem.findScalarPos(u8, row, pos + 1, '"').?;
            const key = row[pos + 1 .. kend];
            const vstart = kend + 2;
            var j = vstart;
            var depth: usize = 0;
            var in_str = false;
            while (j < row.len) : (j += 1) {
                const c = row[j];
                if (in_str) {
                    if (c == '\\') j += 1 else if (c == '"') in_str = false;
                    continue;
                }
                switch (c) {
                    '"' => in_str = true,
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        if (depth == 0) break;
                        depth -= 1;
                    },
                    ',' => if (depth == 0) break,
                    else => {},
                }
            }
            if (rank != null and std.mem.eql(u8, key, "effective_priority") and fieldsWant(fields, "rank")) {
                if (!first) try self.write(",");
                first = false;
                try self.print("\"rank\":\"{s}\"", .{rank.?});
            }
            const want = std.mem.eql(u8, key, "compacted") or for (fields) |f| {
                if (std.mem.eql(u8, f, key)) break true;
            } else false;
            if (want) {
                if (!first) try self.write(",");
                first = false;
                try self.print("\"{s}\":", .{key});
                try self.write(row[vstart..j]);
            }
            pos = j;
        }
        try self.write("}");
    }

    /// One task as a JSON object: id (full), short, title, body, state,
    /// priority, [seq when an arc context is given], tags. Relations stay in
    /// `trk show`.
    ///
    /// `body` is emitted UNCONDITIONALLY, empty string included (01M1FMN25).
    /// It was omitted, and that made the mechanical full-frontier triage a
    /// fan-out mandates — every ready task, scripted, not the top N — impossible
    /// to script: the discriminators that decide a task's bucket (HOLD, DEFER,
    /// RULED, "your call", "NOT resolved") are APPENDED, so they sit at the END
    /// of a long body while the opening paragraphs still read like ordinary
    /// buildable work. Tags and titles were scriptable; everything else needed a
    /// `trk show` per candidate, over 280 tasks. trk already had the body in
    /// hand at that moment — `next`'s own search matches over title+body+tags,
    /// so the filter read it and the emitter dropped it.
    ///
    /// Unconditional, not behind `--with-body`: a flag's failure mode is
    /// forgetting to pass it, which is the silent omission this fixes, spelled
    /// differently. Always present, not omitted-when-empty like `holder`/`seq`,
    /// so a consumer can index it without a guard. And a plain string rather
    /// than a decision-marker boolean: that vocabulary is the caller's, not
    /// trk's — trk stays generic and the grep stays where it belongs.
    ///
    /// Carries the same edge fields as `show --json` (`appendEdgesJson`), always
    /// present (01M32AJ90): with them only on `show`, a caller joining a
    /// frontier against `raised_by` got an ABSENT field, not an empty one, and
    /// the join silently matched nothing — 0 of 221 decisions "blocking"
    /// anything, 161 tasks reported dispatchable when 51 were. `with_body =
    /// false` (`--no-body`) swaps the body for its length: bodies are the bulk
    /// of a broad sweep, and the length still says whether there is one.
    fn appendTaskJson(self: *Cli, id: Ulid, arc_id: ?Ulid, with_body: bool, snips: ?[]const Snip) !void {
        const t = self.store.get(id).?;
        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);
        try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":", .{ &id.text, sid });
        try self.writeJsonString(t.title);
        if (with_body) {
            try self.write(",\"body\":");
            try self.writeJsonString(t.body);
        } else {
            try self.print(",\"body_len\":{d}", .{t.body.len});
        }
        try self.print(",\"state\":\"{s}\"", .{t.state.toString()});
        try self.writePriorityJson(t.priority);
        try self.appendEffectiveJson(id);
        if (self.store.isDecision(id)) try self.write(",\"decision\":true");
        if (self.store.isArc(id)) try self.write(",\"arc\":true");
        if (t.holder) |h| {
            try self.write(",\"holder\":");
            try self.writeJsonString(h);
            try self.print(",\"lease_ts\":{d}", .{t.lease_ts});
        }
        if (try self.seqFor(id, arc_id)) |s| try self.print(",\"seq\":{d}", .{s});
        try self.write(",\"tags\":[");
        for (t.tags.items, 0..) |tg, i| {
            if (i != 0) try self.write(",");
            try self.writeJsonString(tg);
        }
        try self.write("]");
        try self.appendEdgesJson(id);
        if (snips) |sn| try self.writeSnipsJson(sn);
        try self.write("}");
    }

    /// `"priority":null` for an unset (stored 0) priority, else the stored number.
    /// Never a bare 0: consumers read 0 as the HIGHEST priority, and an unset one
    /// ranks 100 (`effective_priority` says so).
    fn writePriorityJson(self: *Cli, p: i64) !void {
        if (p == 0) try self.write(",\"priority\":null") else try self.print(",\"priority\":{d}", .{p});
    }

    /// `effective_priority` (always; the rank the task is ordered at, 100 when
    /// unset, never 0) and, when a stronger open waiter lifts it, `lifted_by`
    /// (the full id of the task whose own rank set it) + `lifted_by_short`.
    /// `priority` stays the stored value, unchanged, for compatibility.
    fn appendEffectiveJson(self: *Cli, id: Ulid) !void {
        const e = self.effOf(id);
        try self.print(",\"effective_priority\":{d}", .{e.rank});
        if (e.lifted_by) |l| {
            var lb: [ulid.len]u8 = undefined;
            try self.print(",\"lifted_by\":\"{s}\",\"lifted_by_short\":\"{s}\"", .{ &l.text, try self.shortId(l, &lb) });
        }
    }

    /// `--offset`/`--limit` over a verb's matching rows, in its output order.
    const Page = struct {
        offset: usize = 0,
        limit: ?usize = null,
        skipped: usize = 0,

        /// Consume one matching row: `.skip` it (still inside the offset),
        /// `.stop` (limit reached), or `.emit` it. `shown` is rows emitted so far.
        fn take(p: *Page, shown: usize) enum { skip, stop, emit } {
            if (p.skipped < p.offset) {
                p.skipped += 1;
                return .skip;
            }
            if (p.limit) |lim| if (shown >= lim) return .stop;
            return .emit;
        }
    };

    // ----------------------------------------------------------- dispatch

    /// Run one CLI invocation. `args` is argv WITHOUT the program name (so
    /// `args[0]` is the subcommand). The store must already be loaded.
    pub fn run(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) return self.usage();
        const cmd = canonicalVerb(args[0]);
        const rest = args[1..];

        // Help routing, BEFORE dispatch. `trk help [<verb>]`, `trk -h`/`--help`,
        // and `trk <verb> --help`/`-h` all explain rather than execute. This also
        // guards the classic agent trap: without it `trk add --help` parses
        // `--help` as the <title> and mints a task literally called "--help".
        if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) {
            if (rest.len > 0) return self.helpFor(rest[0]);
            return self.usage();
        }
        if (argsWantHelp(rest)) return self.helpFor(cmd);

        return self.dispatchVerb(cmd, rest);
    }

    /// `--version` is an alias for the `version` verb. Resolved in one place so
    /// help, flag errors and dispatch all see the same verb name.
    fn canonicalVerb(cmd: []const u8) []const u8 {
        return if (std.mem.eql(u8, cmd, "--version")) "version" else cmd;
    }

    /// True iff `args` names a verb that needs no store (`Verb.store_free`).
    /// main.zig asks this BEFORE store discovery, so those verbs run anywhere
    /// and on a broken store, without main.zig parsing any verb's arguments.
    pub fn isStoreFree(args: []const []const u8) bool {
        if (args.len == 0) return false;
        const v = findVerb(canonicalVerb(args[0])) orelse return false;
        return v.store_free;
    }

    /// Run a store-free verb (see `isStoreFree`) through the same `run` routing
    /// as any other (help, flag errors, the read-only gate) with no store behind
    /// the `Cli`; a store-free verb's handler must never touch `store`/`dir`.
    pub fn runStoreFree(gpa: std.mem.Allocator, io: Io, out: *std.ArrayList(u8), read_only: bool, args: []const []const u8) Error!void {
        var warn: std.ArrayList(u8) = .empty;
        defer warn.deinit(gpa);
        var c: Cli = .{ .gpa = gpa, .io = io, .store = undefined, .dir = undefined, .out = out, .warn = &warn, .read_only = read_only };
        return c.run(args);
    }

    /// Execute `args` (`args[0]` = the verb) with NO help routing: the read-only
    /// gate, then the verb's handler from `verbs`. `run` is this plus help
    /// routing; the MCP front end (`mcp.zig`) calls this directly, because its
    /// argv is built from typed parameters — a body or title that happens to be
    /// the literal text `--help` is data there, never a help request.
    pub fn dispatch(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) return self.usage();
        return self.dispatchVerb(canonicalVerb(args[0]), args[1..]);
    }

    fn dispatchVerb(self: *Cli, cmd: []const u8, rest: []const []const u8) Error!void {
        const v = findVerb(cmd) orelse {
            try self.print("trk: unknown command '{s}'\n", .{cmd});
            return error.UnknownCommand;
        };
        if (self.read_only and isMutating(v, rest)) {
            try self.print("trk: refusing to run '{s}' — TRK_READONLY is set (mutations are disabled)\n", .{cmd});
            return error.ReadOnly;
        }
        self.current_verb = v;
        const in_session = v.session and !(builtin.is_test and self.no_session) and isMutating(v, rest);
        // Everything that can block or fail on I/O we do not control happens
        // BEFORE the lock is taken.
        if (in_session) self.preReadStdin(v, rest);
        defer {
            // deinit, not clearRetainingCapacity: a pre-read nothing consumed
            // (an early usage error such as an unknown flag) still owns its buffer.
            self.clearStdinPre();
        }
        if (in_session) self.store.beginWrite() catch |e| {
            if (e == error.DependencyCycle) try self.write(
                "trk: lines appended to the log since it was loaded close a dependency cycle — nothing was written; fix .tracker/log.jsonl (see `trk list` after removing the offending dep/in line)\n",
            );
            return self.reportWriteFailure(e);
        };
        defer if (in_session) self.store.endWrite();
        v.run(self, rest) catch |e| return self.reportWriteFailure(e);
    }

    /// True iff `rest` asks a verb that has a `--dry-run` flag to only preview.
    /// A preview writes nothing, so it takes no session (no lock, no
    /// `LogChanged`) and needs no write permission.
    fn isDryRun(v: *const Verb, rest: []const []const u8) bool {
        if (!isKnownFlag(v.flags, "--dry-run")) return false;
        var skip = false; // the previous argument was a flag that took this one as its value
        for (rest) |a| {
            if (skip) {
                skip = false;
                continue;
            }
            if (std.mem.eql(u8, a, "--dry-run")) return true;
            if (v.takesValue(a)) skip = true;
        }
        return false;
    }

    /// Pass `e` on, first printing the clean message for the two failures only
    /// the write path's catch-up raises: the log changed under us (nothing was
    /// written), or the lines that landed since load close a dependency cycle.
    fn reportWriteFailure(self: *Cli, e: Error) Error!void {
        if (e == error.LogChanged) try self.print(
            "trk: {s}/{s} changed since it was loaded (rewritten or compacted, or lines landed that a fresh load would order differently) — nothing was written; rerun the command\n",
            .{ tracker.store.tracker_subdir, tracker.store.log_name },
        );
        if (e == error.InvalidUtf8) try self.print(
            "trk: {s} is not valid UTF-8 — nothing was written (re-encode the input as UTF-8)\n",
            .{codec.invalid_utf8_field},
        );
        if (e == error.LocksUnsupported) try self.print(
            "trk: this filesystem does not support file locks (a \\\\wsl$ share?), so trk will not write here: run trk where the files live\n",
            .{},
        );
        if (e == error.LockResourcesExhausted) try self.write(lock_resources_message);
        return e;
    }

    /// True iff `--help` or `-h` appears as a standalone token in `rest`. A flag
    /// *value* of literally "--help" (e.g. `--body --help`) would also trip this,
    /// but "--help" is never a real title/body/tag in practice, so treating it as
    /// a help request everywhere is the right trade for agent ergonomics.
    fn argsWantHelp(rest: []const []const u8) bool {
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
        }
        return false;
    }

    /// Does running verb `v` with `rest` write persisted state? `Verb.mutates`,
    /// or — for a verb whose subcommands differ (`doc set`/`doc unset` vs `doc
    /// list`/`doc resolve`) — whether `rest[0]` is one of its writing
    /// subcommands. `read_only` (`TRK_READONLY`) gates exactly this.
    pub fn isMutating(v: *const Verb, rest: []const []const u8) bool {
        if (isDryRun(v, rest)) return false;
        if (v.mutates) return true;
        if (rest.len > 0) for (v.mutating_subcommands) |sub| {
            if (std.mem.eql(u8, rest[0], sub)) return true;
        };
        // A flag that writes can sit anywhere among the arguments
        // (`tombstones --json --rebuild`), so it is searched for everywhere,
        // skipping the values of value-taking flags exactly as `isDryRun` does.
        var skip = false;
        for (rest) |a| {
            if (skip) {
                skip = false;
                continue;
            }
            for (v.mutating_flags) |mf| if (std.mem.eql(u8, a, mf)) return true;
            if (v.takesValue(a)) skip = true;
        }
        return false;
    }

    pub fn findVerb(name: []const u8) ?*const Verb {
        for (&verbs) |*v| {
            if (std.mem.eql(u8, v.name, name)) return v;
        }
        return null;
    }

    pub const Exposure = union(enum) {
        tools: []const Tool,
        /// Why no MCP tool exists for this verb.
        cli_only: []const u8,

        pub fn toolList(e: Exposure) []const Tool {
            return switch (e) {
                .tools => |t| t,
                .cli_only => &.{},
            };
        }
    };

    pub const Verb = struct {
        name: []const u8,
        run: *const fn (*Cli, []const []const u8) Error!void,
        /// Writes persisted state: an appended log event, a scaffolded
        /// `.tracker/` (`init`), a rewritten snapshot (`compact`), or an
        /// out-file (`render`, `archive`). See `isMutating`.
        mutates: bool = false,
        /// Run in a WRITE SESSION (`Store.beginWrite`): the log's exclusive lock
        /// is taken and the store caught up BEFORE the verb checks or does
        /// anything, so a stale store is refused up front and a verb's several
        /// writes are judged against one state (01M8NWABF). Only meaningful
        /// with `mutates`. False for the verbs that write no log event
        /// (`init`, `render`, `config`, `tombstones`) and for `compact`, which
        /// renames the log and `load`s a second Store (a shared flock under our
        /// own exclusive one would never return); `compact` is
        /// orchestrator-only and serialized by contract.
        session: bool = true,
        /// For a verb that is otherwise read-only: the subcommands that write.
        mutating_subcommands: []const []const u8 = &.{},
        /// For a verb that is otherwise read-only: flags that make it write,
        /// matched anywhere in the arguments (see `isMutating`).
        mutating_flags: []const []const u8 = &.{},
        /// Every subcommand a verb with subcommands accepts (`doc`, `config`);
        /// `trk version --json` reports it so a caller can test for `config set`.
        /// A superset of `mutating_subcommands` (a test pins that).
        subcommands: []const []const u8 = &.{},
        /// Needs no store: main.zig runs it via `runStoreFree` before any store
        /// discovery or load, so it works outside a repo and on a broken store.
        /// Its handler must not touch `Cli.store` or `Cli.dir`.
        store_free: bool = false,
        /// The MCP tools this verb is exposed as (`mcp.zig`), or the reason it
        /// is CLI-only; a verb cannot be left unexposed without saying why.
        exposure: Exposure,
        /// Every flag THIS verb's parser accepts, for the near-miss suggestion
        /// in `unknownFlag` (01M1FMMFZ) — the whole class of error there is
        /// someone reaching for the plural of a repeatable option, and naming
        /// the right spelling turns a hunt into a glance. A verb that takes no
        /// flags leaves it empty. Kept in the table rather than beside each
        /// parse loop so the message does not need the loop's locals, and
        /// asserted against the verb's own help text by a cli_test arm — the
        /// same "flags live in one place" rule mcp_test.zig already enforces
        /// for the tool schemas.
        flags: []const []const u8 = &.{},
        /// The subset of `flags` that consume the NEXT argument as their value
        /// (`--out <path>`). Only needed for a verb with a `--dry-run`, so the
        /// gates that look for it (`isDryRun`) never mistake a flag's value for
        /// the flag: `archive --out --dry-run` writes a file NAMED `--dry-run`.
        value_flags: []const []const u8 = &.{},
        /// Flags the parser no longer accepts but still recognises, to refuse
        /// with a "was removed" message naming the replacement rather than a
        /// typo. Not in `flags`; skipped like a value flag by the `--dry-run`
        /// and read-only scans. The parser and the tests both read this.
        removed_flags: []const []const u8 = &.{},
        /// Flags deliberately absent from this verb's MCP tool, each with the
        /// reason (a test keeps them out of the tool's parameters).
        cli_only_flags: []const struct { flag: []const u8, why: []const u8 } = &.{},
        /// Full synopsis + purpose + key flags + an example — `trk <verb>
        /// --help`, and the MCP tool description.
        text: []const u8,

        /// Does `arg` consume the next argument as its value, for the scans
        /// that must not mistake that value for a flag?
        fn takesValue(v: *const Verb, arg: []const u8) bool {
            return isKnownFlag(v.value_flags, arg) or isKnownFlag(v.removed_flags, arg);
        }

        /// Is `name` (a flag, `=value` stripped) one this verb refuses as removed?
        pub fn isRemoved(v: *const Verb, name: []const u8) bool {
            return isKnownFlag(v.removed_flags, name);
        }
    };

    /// THE verb table: dispatch, `--help`, the read-only gate and the MCP tool
    /// list all derive from it, so none of them can drift from the others.
    pub const verbs = withGeneratedHelp(&verb_table);

    const verb_table = [_]Verb{
        .{ .name = "init", .run = &cmdInit, .session = false, .mutates = true, .exposure = .{ .cli_only = "scaffolds a store; the server serves an existing one" }, .flags = &.{ "--out", "--force", "--no-gitattributes", "--no-gitignore" }, .text =
        \\trk init [--out <path>] [--force] [--no-gitattributes] [--no-gitignore]
        \\  Scaffold a fresh tracker: .tracker/ + an empty log, a config.json
        \\  (render.out defaults to docs/TODO.md; set it with --out), a
        \\  .tracker/.gitattributes, a .tracker/.gitignore, and a starter TODO.md.
        \\  Idempotent + non-destructive: never overwrites an existing TODO.md,
        \\  .gitattributes, or .gitignore; --force rewrites config.json only.
        \\  The .gitattributes union-merges log.jsonl (parallel-worktree appends
        \\  combine) and the tombstone index + bodies files, and pins snapshot.jsonl +
        \\  quarantine.jsonl to the text driver (a raced compact must surface as a
        \\  conflict). It goes INSIDE .tracker/
        \\  on purpose: git resolves attributes per directory and the nearest file
        \\  wins, so a later root-level `*.jsonl` glob cannot capture the baselines.
        \\  --no-gitattributes skips it (a repo managing attributes centrally).
        \\  The .gitignore ignores compact's backup/ runs (a bounded but nonzero
        \\  pre-rewrite copy on every compact, see `trk compact --help`) and a
        \\  crash-orphaned atomic-write temp file, for the same INSIDE-.tracker/
        \\  reason as the attributes file. --no-gitignore skips it likewise.
        \\  e.g.  trk init            trk init --out TODO.md
        },
        .{ .name = "add", .run = &cmdAdd, .mutates = true, .exposure = .{ .tools = &add_tools }, .flags = &.{ "--body", "--tag", "--needs", "--doc", "--in", "--seq", "--arc", "--priority", "-v", "--verbose" }, .text =
        \\trk add "<title>" [--body <s>] [--tag <t> ...] [--doc <doc_id[#section]> ...]
        \\       [--in <arc> [--seq <n>]] [--arc] [--needs <id> ...] [--priority <n>] [-v]
        \\  Create a task. Prints ONLY the new full ULID (scriptable: ID=$(trk add "x"));
        \\  -v/--verbose prints the friendly "added <short> (<full>)" instead. --needs
        \\  wires prerequisite edges, --in adds it to an EXISTING, ALREADY-DECLARED arc as
        \\  a member (refused with UndeclaredArc otherwise — declare it first with `trk
        \\  arc`), --arc declares THIS new task itself an arc root (even with zero members
        \\  yet, and needs no prior declaration), --doc
        \\  attaches a design pointer (register the id first with `trk doc set`).
        \\  --priority: int, LOWER SORTS FIRST, and unset ranks 100 — so --priority 10
        \\  raises a task above untouched ones and --priority 500 sinks it below them
        \\  (unless an open task that `needs` it ranks higher, which lifts it: see `trk next`).
        \\  `--priority 0` means unset (back to the default rank), not "strongest".
        \\  `--body -` reads the body from STDIN (one trailing newline trimmed).
        \\  A title or tag may not contain a newline (it renders on one line); `edit`
        \\  and `decision` refuse the same.
        \\  Neither --in nor --arc given -> a stderr warning (never
        \\  stdout); escalate to a hard error via .tracker/config.json's add.arcless.
        \\  A `--tag arc:<slug>` is a DEPRECATED way to mark an arc (still honored, but
        \\  warns) — use --arc instead.
        \\  e.g.  trk add "Add dark mode" --tag ui --in 01KVX4K0 --needs 01KWZJFRR
        \\        trk add "Ship v2" --arc
        },
        .{ .name = "dep", .run = &cmdDep, .mutates = true, .exposure = .{ .tools = &dep_tools }, .flags = &.{"--needs"}, .text =
        \\trk dep <needer> --needs <prereq> [--needs <prereq> ...]
        \\  Make <needer> require prerequisite <prereq> (a `needs` edge). ONE positional,
        \\  the prereq(s) flagged: two bare positionals of the same type could be swapped
        \\  by accident, and the swap produced a VALID edge pointing the wrong way — wrong
        \\  DAG, wrong ready frontier, no error. The bare `trk dep A B` form is now a hard
        \\  usage error naming the fix. Rejected if it would close a cycle; undo with
        \\  `trk undep <needer> --needs <prereq>`.
        \\  `dep`/`in` are NOT interchangeable: `dep` only adds DAG ordering (and, as a
        \\  side effect, reachability-membership if the prereq belongs to an arc) — it
        \\  never by itself makes anything an arc. See `trk in --help`.
        \\  ALSO rejected if <needer> is a (direct or transitive) member of <prereq>'s
        \\  arc: an arc can't finish while an open member waits on it, so a member
        \\  needing its own arc is a permanent self-wait, not an ordinary cycle. A
        \\  prereq in a DIFFERENT arc — or the whole of a different arc — is unaffected.
        \\  e.g.  trk dep 01KX6H4V --needs 01KX6H48   (init needs config)
        },
        .{ .name = "undep", .run = &cmdUndep, .mutates = true, .exposure = .{ .tools = &undep_tools }, .flags = &.{"--needs"}, .text =
        \\trk undep <needer> --needs <prereq> [--needs <prereq> ...]
        \\  Remove the <needer> needs <prereq> edge (tombstoned; a no-op if absent).
        \\  Exact argument shape as `trk dep`, so undoing an edge is the same sentence
        \\  with one verb changed. The bare two-positional form is a hard usage error.
        \\  e.g.  trk undep 01KX6H4V --needs 01KX6H48
        },
        .{ .name = "in", .run = &cmdIn, .mutates = true, .exposure = .{ .tools = &in_tools }, .flags = &.{"--seq"}, .text =
        \\trk in <task> <arc> [--seq <n>]
        \\  Add <task> to arc <arc> as a DIRECT member, optionally ordered by --seq.
        \\  <arc> MUST already be a declared arc (`trk arc <arc>` / `trk add --arc`) —
        \\  `in` no longer mints one on the fly. Rejected with `UndeclaredArc` if it
        \\  isn't; declare it first, then retry.
        \\  ARGUMENT ORDER: <task> FIRST, <arc> SECOND — the opposite of how you'd say
        \\  "arc needs task" via `trk dep <arc> <task>`. Reversing it (`trk in <arc>
        \\  <task>`) either fails outright (if <task> was never declared an arc — the
        \\  common case, and the whole point of the declared-arc requirement above) or,
        \\  if BOTH ids happen to already be declared arcs, silently makes <arc> a
        \\  member of <task> instead, exactly backwards. If unsure, verify after with
        \\  `trk tree <arc>` (the new task should appear nested under it) or
        \\  `trk show <task>` (its `arcs:` list should include <arc>).
        \\  A backwards call between two already-declared arcs is fixed with
        \\  `trk unin <task> <arc>` — same argument order as this command, NOT swapped
        \\  (see `trk unin --help`).
        \\  `in` and `dep` are NOT interchangeable: `in` is the membership-authoring
        \\  primitive (requires <arc> already declared, per above); `dep` only adds a
        \\  `needs` prerequisite edge, and merely auto-JOINS an existing arc via
        \\  reachability when the prereq's dependent is already a member.
        \\  Rejected if <task> already (directly or transitively) NEEDS <arc>: the
        \\  membership would close the same self-wait loop `dep` guards against, just
        \\  from the other direction — see `trk dep --help`. Also rejected if <task>
        \\  and <arc> are the same id (a task cannot be a member of itself).
        \\  e.g.  trk arc 01KVX4K0               (declare 01KVX4K0 an arc, once)
        \\        trk in 01KX6H4V 01KVX4K0       (add 01KX6H4V to arc 01KVX4K0)
        },
        .{ .name = "unin", .run = &cmdUnin, .mutates = true, .exposure = .{ .tools = &unin_tools }, .text =
        \\trk unin <task> <arc>
        \\  Remove the <task> in <arc> membership edge (tombstoned; a no-op if
        \\  absent). Exact mirror of `undep`, for the `in` edge kind. Same argument
        \\  order as `trk in` (task first, arc second) — do NOT swap.
        \\  To undo a swapped-argument `trk in` mistake, replay the SAME two ids in
        \\  the SAME (wrong) order you originally typed, just with `unin` swapped
        \\  in for `in` — e.g. if `trk in A B` was meant to be `trk in B A`, the fix
        \\  is `trk unin A B` (not `trk unin B A`), because the edge that actually
        \\  got written has A in the task slot and B in the arc slot.
        \\  e.g.  trk unin 01KX6H4V 01KVX4K0
        },
        .{ .name = "arc", .run = &cmdArc, .mutates = true, .exposure = .{ .tools = &arc_tools }, .flags = &.{ "--undo", "--standing" }, .text =
        \\trk arc <id> [--undo] [--standing [--undo]]
        \\  Declare <id> an arc root (an `arcDeclare` event), independent of whether any
        \\  task is `in` it — the fix for an arc with genuinely zero members yet (a real
        \\  goal with no work filed), which a direct-`in`/reachability check alone cannot
        \\  express. `--undo` retracts the declaration (a no-op if <id> is still an arc
        \\  via an `in` member) and also clears any standing mark. `trk add --arc`
        \\  declares a brand-new task in one step.
        \\  --standing marks <id> a STANDING arc: a perpetual category (housekeeping,
        \\  the debug/observability substrate) rather than a completable goal — it
        \\  never surfaces in `trk next`, drained or not, but still accepts new `in`
        \\  members. Declares the arc in the same act. `--standing --undo` clears
        \\  JUST the standing mark, leaving the arc declaration intact.
        \\  `trk state <arc> claimed --holder <who>` HOLDS the arc: <who> alone hands
        \\  out its members until the root is released (see `trk state --help`).
        \\  e.g.  trk arc 01KX6H4V           trk arc 01KX6H4V --undo
        \\        trk arc 01KVKHBZQ --standing           trk arc 01KVKHBZQ --standing --undo
        },
        .{ .name = "decision", .run = &cmdDecision, .mutates = true, .exposure = .{ .tools = &decision_tools }, .flags = &.{ "--from", "--blocks", "--in", "--seq", "--tag", "--body", "-v", "--verbose" }, .text =
        \\trk decision "<question>" [--from <id>] [--blocks <id> ...] [--in <arc> [--seq <n>]]
        \\               [--tag <t> ...] [--body <s>] [-v]
        \\  Raise a fork as its OWN node, at the moment you write it. Prints ONLY the
        \\  new ULID (scriptable); -v prints the friendly form. A decision is a task
        \\  declared a decision — it is excluded from `next` (a question is not
        \\  buildable work), it cannot be leased or submitted, and it cannot also be an
        \\  arc root.
        \\  --from <id>: PROVENANCE — that task raised this fork. No scheduling effect.
        \\  --blocks <id> (repeatable): an ordinary `needs` edge — that task waits for
        \\  the ruling. SEPARATE from --from on purpose: a fork noticed while doing a
        \\  task usually does NOT stop it, so blocking is opt-in. --blocks names the
        \\  task that WAITS, so the edge direction is stated rather than positional.
        \\  Resolve it with `trk rule <id> "<the ruling>"`, which records the answer,
        \\  closes the decision and thereby releases everything --blocks held back.
        \\  Sweep the open ones with `trk list --decision --state open`.
        \\  -v/--verbose prints the friendly form instead of the bare id.
        \\  e.g.  trk decision "does TODO.md want the annotation?" --from 01M2V2TSA --blocks 01M2V2TSA
        \\        trk decision "should trk support multi-user?"
        },
        .{ .name = "migrate-decisions", .run = &cmdMigrateDecisions, .mutates = true, .exposure = .{ .cli_only = "one-shot migration an orchestrator runs once, whose second pass is a report a human reads and acts on" }, .flags = &.{ "--from-tag", "--dry-run" }, .value_flags = &.{"--from-tag"}, .text =
        \\trk migrate-decisions --from-tag <tag> [--dry-run]
        \\  One-shot migration off a legacy decision CONVENTION (a tag plus forks
        \\  written in prose) onto the mechanism. No default tag: the convention is
        \\  your repo's, not trk's.
        \\  SPLITS each task carrying <tag>. Those are CARRIERS — work and fork in one
        \\  body — so declaring one a decision outright would let `rule` close unbuilt
        \\  work. Instead it mints a decision node, wires `raises` back to the
        \\  original, leaves the original as work, and strips the tag. The decision is
        \\  a SCAFFOLD: no body text is copied or parsed, because only you know which
        \\  sentence is the fork. Retitle it, then wire what waits on it with `trk dep`.
        \\  REPORTS prose forks: body lines matching the legacy markers (OPEN QUESTION,
        \\  FIX NOTE, your call, TODO, plus <tag> itself) on tasks with no tag. It
        \\  files NOTHING from that scan. This is the only body scan left in trk, and
        \\  the only one there will be — `archive` no longer scans at all, so nothing
        \\  else will ever find these.
        \\  Re-runnable, and idempotent: a second run finds no tags. Re-run it after
        \\  integrating a lane that forked from a pre-migration base, since such a lane
        \\  keeps appending the old tag. --dry-run reports without writing.
        \\  e.g.  trk migrate-decisions --from-tag scott-decision --dry-run
        },
        .{ .name = "migrate-arcs", .run = &cmdMigrateArcs, .mutates = true, .exposure = .{ .cli_only = "one-time deliberate repair" }, .text =
        \\trk migrate-arcs
        \\  One-time (but idempotent/re-runnable) migration, two passes: (1) for every
        \\  task carrying a legacy `arc:<slug>` tag, emit an `arcDeclare{declared:true}`
        \\  and strip the tag; (2) for every id that is an arc ONLY because some task
        \\  carries a direct `in` edge naming it (never explicitly declared), emit an
        \\  `arcDeclare{declared:true}` for it too. Prints what it changed, one line per
        \\  migrated task, plus a summary count. A second run finds nothing — safe to
        \\  re-run blind.
        },
        .{ .name = "migrate-shorts", .run = &cmdMigrateShorts, .mutates = true, .exposure = .{ .cli_only = "one-time deliberate repair (`--min` rewrites frozen ids)" }, .flags = &.{"--min"}, .text =
        \\trk migrate-shorts [--min <n>]
        \\  One-time (but idempotent/re-runnable) migration: for every task with no
        \\  FROZEN short id yet, freeze it at its CURRENT dynamically-computed short
        \\  (a `setShort` event) so it never again changes on add/archive/compact.
        \\  A second run finds nothing (every task now has a frozen short) — safe to
        \\  re-run blind. LIMITATION: if a prior `compact` already shortened/changed an
        \\  id's displayed prefix, that PRE-compact value is not recorded anywhere and
        \\  cannot be recovered — this freezes whatever prefix is CURRENT right now,
        \\  which is the only recoverable baseline. Going forward, frozen ids are stable.
        \\
        \\  --min <n>  REPAIR mode: freeze/re-freeze every task at max(its current
        \\  short length, n), collision-checked. Without --min, an already-frozen
        \\  short is NEVER touched; --min is the one exception that DELIBERATELY
        \\  LENGTHENS an already-frozen short shorter than n — this CHANGES an id a
        \\  prior run already froze (e.g. every id you'd already written down at 8
        \\  or 6 chars becomes longer). Run it once, on purpose, not routinely.
        \\  e.g.  trk migrate-shorts --min 9
        },
        .{ .name = "state", .run = &cmdState, .mutates = true, .exposure = .{ .tools = &state_tools }, .flags = &.{ "--holder", "--despite-hold" }, .cli_only_flags = &.{.{ .flag = "--despite-hold", .why = "overrides another holder's arc; a judgment for whoever dispatches both, not for an agent whose claim was just refused" }}, .text =
        \\trk state <id>... <open|claimed|submitted|done|blocked|dropped> [--holder <who>]
        \\          [--despite-hold]
        \\  Set a task's state. Several ids set them all in one call, ALL-OR-NOTHING:
        \\  every id and transition is checked first, and if any is refused nothing is
        \\  written and each refusal is reported. A repeated id is written once.
        \\  The state goes LAST: `trk state done <id>` is a usage error.
        \\  Lifecycle: open -> claimed -> submitted -> done, with
        \\  `trk release` (claimed -> open) as the release.
        \\  `claimed` is the LEASE — "this task is taken": it leaves `trk next` so
        \\  nobody else is handed it. It REQUIRES --holder <who> (a lane or worktree
        \\  name — whatever `trk release --holder` will later name). Only an OPEN
        \\  task can be claimed; claiming a task someone already holds is refused.
        \\  Claiming an ARC ROOT holds the arc: its holder hands out every member (by
        \\  `in` or by `needs`), those filed later included. A claim on a member by
        \\  anyone else is then refused (`arc_held`), unless the claimer holds another
        \\  arc the task is in; claiming a nested arc's root is not. --despite-hold
        \\  (claimed only, CLI only) overrides that one refusal. No other state change
        \\  is affected by a hold. `trk next --unheld` leaves held arcs out.
        \\  `submitted` is COMPLETION PENDING VERIFICATION ("this commit completes the
        \\  task"), safe for a compile-only builder to write in the same commit as
        \\  the implementing change. It stays in TODO.md (marker `[s]`), does NOT
        \\  satisfy a dependent's prereq, and does NOT appear in `trk next`. The
        \\  orchestrator's post-gate reconcile promotes it to `done` or demotes it
        \\  to `open`; `trk list --state submitted` is that queue. (Before the lease
        \\  existed this state was spelled `claimed` — to report completion, write
        \\  `submitted`.)
        \\  `done` drops it from TODO.md and queues it for `trk archive` — it asserts
        \\  the work is finished (a consumer defines how: Enix writes it at the verified merge); `dropped` = won't-do (also leaves TODO.md);
        \\  `blocked` is a manual hold. Ids accept any unique prefix.
        \\  e.g.  trk state 01KX6H48 claimed --holder lane-3
        \\        trk state 01KX6H48 submitted
        \\        trk state 01KX6H48 01KX6H49 01KX6H4A done
        },
        .{ .name = "release", .run = &cmdRelease, .mutates = true, .exposure = .{ .tools = &release_tools }, .flags = &.{ "--holder", "--json" }, .text =
        \\trk release <id> [--holder <who>]
        \\trk release <id>... --holder <who> [--json]
        \\trk release --holder <who>
        \\  Release a lease (claimed -> open), putting the task back in `trk next`.
        \\  With an id: releases that task's lease; adding --holder asserts who holds
        \\  it and refuses if someone else does. With only --holder: releases every
        \\  task that holder has claimed — the teardown for a lane that finished or
        \\  died. A task that is not claimed is reported and left alone.
        \\  Several ids release a named subset of that holder's leases in one write;
        \\  --holder is then required. NOT all-or-nothing: each id <who> does not hold
        \\  is reported and left alone while the rest are released. Exit 1 if any id is
        \\  held by someone else or unknown (those lines go to stderr), else 0: an id
        \\  already open or finished is fine. --json (ids and --holder required, one id
        \\  is enough) prints a row per id: {id, short, result, holder?}, result =
        \\  released | not_held | held_by_other (with that `holder`) | unknown (`id` as
        \\  typed, `short` null).
        \\  Releasing a claimed ARC ROOT ends the hold on its arc (`trk state --help`);
        \\  leases on its members stay.
        \\  The written release names the holder and applies ONLY while that holder
        \\  still holds the task, so a lane's `submitted` that merges in after the
        \\  release still wins, and a stale release never undoes someone else's newer
        \\  lease. (`trk state <id> open` is the unconditional override.)
        \\  e.g.  trk release --holder lane-3        trk release 01KX6H48
        \\        trk release 01KX6H48 01KX6H49 --holder lane-3
        },
        .{ .name = "next", .run = &cmdNext, .exposure = .{ .tools = &next_tools }, .flags = &.{ "--arc", "--not-tag", "--not-word", "--limit", "--offset", "--no-body", "--json", "--word", "--kind", "--count", "--in", "--any", "--snippet", "--fields", "--holder", "--priority", "--count-by", "--tag", "--view", "--as-holder", "--if-done", "--unheld" }, .text =
        \\trk next [--arc <id> [--as-holder <h>]] [--view <name>] [--tag <t> ...]
        \\         [--not-tag <t> ...] [--not-word <term> ...] [--if-done <id> ...] [--limit <n>]
        \\         [--offset <n>] [--kind <k>[,<k>] ...] [--count | --count-by <key>]
        \\         [--priority unset|set|<lo>..<hi>] [--json [--no-body]]
        \\         [--in <f>[,<f>] ...] [--any] [--snippet <n>] [<term> | --word <term> ...]
        \\         [--fields <k>[,<k>] ...] [--unheld]
        \\  The ready frontier: open tasks whose prereqs are ALL met, ordered by
        \\  EFFECTIVE priority: a task's own rank (unset = 100, lower first) lifted to
        \\  the strongest rank of any open-ish task that `needs` it, transitively — a
        \\  prereq never ranks below its waiter. Completed tasks and arc roots' OWN
        \\  ranks lift nothing (a root does pass a lift it receives on to its own
        \\  `needs` prereqs). A row's [seq/rank] shows the effective rank: `unset`
        \\  when stored unset and not lifted, `N^` when lifted to N; `trk show` names
        \\  the lifter and `trk lint` lists the stored inversions. Read-time only:
        \\  nothing is written, no edit is refused. Paging (--offset/--limit) follows
        \\  this order, so a concurrent priority or dep edit can shift pages.
        \\  An arc root is a container: it is held back until its non-parked members are finished,
        \\  then surfaces once as the close-out prompt (`trk state <root> done` marks
        \\  the goal complete and unblocks anything that needs the arc) — UNLESS the
        \\  arc is marked --standing (`trk arc`), in which case it never surfaces.
        \\  Bare <term>s (or --word <term>; repeatable, ANDed) are a case-insensitive
        \\  substring search over title+body+tags. --not-tag <t> (repeatable, ANDed
        \\  exclusion) drops any task carrying that tag. Whatever blocker tags a repo
        \\  uses, its autonomous-eligible bucket is then one bare command:
        \\    trk next --not-tag <blocker-tag> --not-tag <other-blocker-tag>
        \\  --tag <t> (repeatable, ANY) keeps only tasks carrying one of those tags.
        \\  --view <name> applies a named selection from .tracker/config.json:
        \\  `views.<name>.not_tags` (drop tasks carrying any) and optional
        \\  `views.<name>.tags` (keep only tasks carrying any). Set one with
        \\    trk config set views.dispatch.not_tags '["metal","scott-testing"]'
        \\  An explicit --tag overrides the view: it replaces the view's `tags` and
        \\  lifts the view's exclusion of that same tag, so hidden tasks stay
        \\  reachable (`--view dispatch --tag metal`); the view's other exclusions and
        \\  any explicit --not-tag still apply. An unknown view is an error naming the
        \\  configured ones; a malformed `views` entry is ignored with a load warning.
        \\  --as-holder <h> (needs --arc) is a lease holder's view of that arc's
        \\  frontier: the arc's members, nested ones included, that are open OR claimed
        \\  by <h>, with the same readiness rule (every prereq done, dropped or
        \\  archived; a prereq still claimed does NOT count as met, even by <h>). The
        \\  arc's root, nested arc roots and decisions are never listed. Without it,
        \\  `next` never shows leased work.
        \\  A HELD ARC is one whose root is claimed (`trk state --help`): its holder
        \\  hands out the members. They are still listed, each row marked
        \\  `held: <holder>` (comma-joined when several), with a tail line counting them
        \\  by holder and arc; in --json the row's `arcs[]` entry for the held arc
        \\  carries `holder`. --unheld drops every member of any held arc: the frontier
        \\  for a dispatcher that is not the holder. It composes with every other flag;
        \\  the tail then says how many matching rows it withheld and for whom (on
        \\  STDERR under --count and --count-by; never under --json).
        \\  --if-done <id> (repeatable) is a hypothetical: treat that task as done, so
        \\  "what would closing X unblock" is `trk next --if-done X`. The listed tasks
        \\  themselves leave the frontier (they are treated as closed). Reads only;
        \\  composes with --arc, --as-holder, --view, --count and --count-by. An unknown
        \\  id is an error. The answer is what `next` would say after really closing
        \\  them: an arc whose last open member is listed surfaces its close-out
        \\  prompt, while a `needs` on a root still waits on the root's state (unless
        \\  the root itself is listed). The withheld-by-decisions tail follows suit.
        \\  DECISIONS are excluded structurally, not by tag: a fork is a question, not
        \\  buildable work, so it never enters the frontier and no --not-tag term is
        \\  needed for it. When work is held back waiting on an unruled fork, a tail
        \\  line says how much and points at `trk list --decision --state open` — the
        \\  exclusion would otherwise make `next` go empty with no explanation.
        \\  --json carries no such tail (an array has nowhere to put one) and no
        \\  decision rows: ask `trk list --decision --state open` instead.
        \\  --json emits a machine-readable array, one object per task, carrying the
        \\  full BODY as well as id/short/title/state/priority/seq?/tags/decision? and
        \\  every edge `trk show --json` carries (raises, raised_by, prereqs,
        \\  dependents, arcs, docrefs; always present, empty when there are none) —
        \\  the whole frontier is then triageable and JOINABLE in one call, with no
        \\  follow-up `trk show` per candidate.
        \\  --not-word <term> (repeatable) drops any task whose title+body+tags
        \\  contain it: the exclusion half of --word. --offset <n> skips the first n
        \\  matching rows; with --limit it pages a sweep too big for one response
        \\  (a page shorter than --limit is the last). --no-body swaps each row's
        \\  body for body_len — bodies are the bulk of a broad sweep.
        \\  --in title|body|tags (repeatable, or comma-separated) restricts WHERE terms
        \\  are looked for (default: all three). It scopes --not-word the same way, so
        \\  `--in title X --not-word Y` drops only tasks whose TITLE contains Y. --any
        \\  makes the positive terms OR instead of AND (--not-word is always OR).
        \\  --snippet <n> adds an excerpt of up to n CHARACTERS (Unicode codepoints)
        \\  either side of each match, one per matching field (title, body, first
        \\  matching tag), whitespace collapsed first, with an ellipsis at each cut
        \\  edge: an indented `field: text` line under the row, or a `snippets`
        \\  array of {field,text} in --json. --any and --snippet need a
        \\  positive search term (--in also accepts a --not-word), and a term may not be empty or blank (usage
        \\  errors otherwise).
        \\  --fields <k>[,<k>] ... (repeatable): the opt-in compact --json row, only the
        \\  named keys in the row's own order; needs --json, refused with --count.
        \\  Compacted rows honour it and always keep `compacted`. Over MCP: `fields`.
        \\  An unknown key is a usage error that lists the valid ones (show-only keys
        \\  such as `query`/`resolution` are not valid here). In --json a row's
        \\  `priority` is the stored rank, `null` when unset (never 0, which reads as
        \\  highest); `effective_priority` is the rank it sorts at.
        \\  --kind task|decision|arc (repeatable, or comma-separated) keeps only that
        \\  nature: task = neither an arc root nor a decision, decision = a declared
        \\  decision, arc = an arc root. `next` never holds decisions, so a --kind
        \\  that includes `decision` (even `task,decision`) is an ERROR, not an empty
        \\  result: a silent 0 would read as "no decisions pending". Ask
        \\  `trk list --decision --state open` instead. --kind task and --kind arc
        \\  (the close-out prompts) are fine.
        \\  --count prints ONLY the number of matching rows as a bare integer, with
        \\  or without --json (and over MCP). It is the READY set `next` would return under the same
        \\  filters, ignoring --limit and --offset (the whole match, not a page).
        \\  stdout is the number alone, always: no "(nothing ready)" line and no
        \\  withheld tail. In plain-text count mode the withheld-by-decisions note
        \\  goes to STDERR as a warning line instead; with --json (and so over MCP)
        \\  it is dropped.
        \\  --holder is a `list` filter and an ERROR here: `next` never holds leased
        \\  work, so it would always be empty and read as "nothing leased". Use
        \\  `trk list --holder <h>`.
        \\  --priority unset|set|<lo>..<hi> filters
        \\  by rank: `unset` = stored rank never set, `set` = stored rank set (both test
        \\  the STORED value, so a task lifted by a waiter still counts as unset); a
        \\  range is INCLUSIVE, either end may be omitted (`..10`, `50..`), and tests
        \\  the EFFECTIVE rank (the number rows are ordered by: unset = 100, lifted =
        \\  the lifted value), so `50..150` includes unset tasks. A bad value or an
        \\  empty range (lo > hi, or `..`) is a usage error.
        \\  --count-by state|tag|arc|holder|rank counts exactly the rows --count counts
        \\  (every filter honoured, --limit/--offset ignored), grouped: `key<TAB>n`
        \\  lines sorted by key and nothing else (stdout; `\\`, TAB and newline in a key
        \\  are written \\, \t, \n), or [{"key":..,"n":..}] under --json (key null
        \\  for no value). Mutually exclusive with --count. A task counts once per value of a
        \\  multi-valued key: once per tag and once per arc (arc key = the arc's short
        \\  id), so tag/arc sums can exceed --count; an untagged or arc-less task is
        \\  the empty key (a line starting with a tab; null in JSON). state, holder and
        \\  rank are single-valued and always sum to --count.
        \\  holder: the leaseholder, or the empty key for a task nobody holds. rank: the
        \\  EFFECTIVE rank number, so a lifted task groups with its numeric value;
        \\  `unset` only for a task displayed unset (stored unset AND not lifted); sorted
        \\  numbers, then `unset`, then the empty key.
        \\  e.g.  trk next           trk next parser windowed
        \\        trk next --priority ..50 --count-by arc
        },
        .{ .name = "list", .run = &cmdList, .exposure = .{ .tools = &list_tools }, .flags = &.{ "--arc", "--no-arc", "--decision", "--all", "--state", "--tag", "--not-tag", "--not-word", "--limit", "--offset", "--no-body", "--json", "--word", "--kind", "--count", "--in", "--any", "--snippet", "--fields", "--holder", "--priority", "--count-by", "--stale", "--unheld" }, .text =
        \\trk list [--arc <id> | --no-arc] [--decision [--stale <days>]] [--all] [--state <s>] [--tag <t>]
        \\         [--not-tag <t> ...] [--not-word <term> ...] [--limit <n>] [--offset <n>]
        \\         [--kind <k>[,<k>] ...] [--count | --count-by <key>]
        \\         [--holder <h>] [--priority unset|set|<lo>..<hi>] [--json [--no-body]]
        \\         [--in <f>[,<f>] ...] [--any] [--snippet <n>] [<term> | --word <term> ...]
        \\         [--fields <k>[,<k>] ...] [--unheld]
        \\  Rows are ordered by EFFECTIVE priority (see `trk next --help`), ULID order
        \\  within a rank, and each shows it as `[rank]` (`unset`, `N`, or `N^` when
        \\  lifted); --offset paging follows that order, so a concurrent priority or
        \\  dep edit can shift pages. --json rows carry `priority` (stored) and `effective_priority`
        \\  (+ `lifted_by`, `lifted_by_short` when a waiter lifts it).
        \\  REMAINING work by default — open/blocked/claimed/submitted. Completed
        \\  states (done/dropped/archived) are hidden unless you ask: --state done is
        \\  the archive queue, --state archived the graduated set, --all the union.
        \\  Filterable by arc/state/tag and
        \\  the same bare-term search as `next`. --not-tag (repeatable, ANDed
        \\  exclusion) drops any task carrying that tag. --no-arc lists every task in
        \\  NO arc (by the unified isArc/membership model, including needs-
        \\  reachability) — the completeness query for "sort everything into arcs";
        \\  mutually exclusive with --arc. --decision lists only declared decisions —
        \\  by default the OPEN ones, which is the pre-dispatch "what is still waiting
        \\  on a call" sweep. A declaration is nature and survives its ruling, so
        \\  `--decision --state done` is every fork ruled but not yet graduated, and
        \\  `--decision --all` adds the graduated ones. It is NOT a complete index of
        \\  every fork ever raised: `archive` graduates a ruled decision like any
        \\  other finished task, and the RULING (not just the question) is what lands
        \\  in the changelog — see `trk archive --help`. --stale <days> (needs
        \\  --decision) narrows to STALE decisions: open, with no waiter (nothing
        \\  `needs` it, in any state), whose own newest event and every raiser's
        \\  (`raises`) newest event are all older than <days> days. "Newest event" is
        \\  the task's last scalar write (add, state, title, body, tag, priority);
        \\  edges (dep, raises) do not count, and a decision someone waits on is never
        \\  stale. Compacted rows never match. --json for machine-readable output (same
        \\  object shape as `next --json`: body and every edge included). --not-word,
        \\  --offset and --no-body work as in `next --help`.
        \\  A member of a HELD arc (its root is claimed; the root counts as a member) is
        \\  marked `held: <holder>`, and in --json its `arcs[]` entry carries `holder`.
        \\  --unheld drops every such row, compacted members included.
        \\  Over MCP a reply has a size bound (`trk mcp-serve --help`), and a `list`
        \\  past it is REFUSED, never truncated: on a large store that is the
        \\  unfiltered list, `all: true` above all. Search with a `term` or `tag`,
        \\  page with `limit`/`offset`, or drop bodies with `no_body`.
        \\  --in title|body|tags (repeatable, or comma-separated) restricts WHERE terms
        \\  are looked for (default: all three). It scopes --not-word the same way, so
        \\  `--in title X --not-word Y` drops only tasks whose TITLE contains Y. --any
        \\  makes the positive terms OR instead of AND (--not-word is always OR).
        \\  --snippet <n> adds an excerpt of up to n CHARACTERS (Unicode codepoints)
        \\  either side of each match, one per matching field (title, body, first
        \\  matching tag), whitespace collapsed first, with an ellipsis at each cut
        \\  edge: an indented `field: text` line under the row, or a `snippets`
        \\  array of {field,text} in --json. --any and --snippet need a
        \\  positive search term (--in also accepts a --not-word), and a term may not be empty or blank (usage
        \\  errors otherwise).
        \\  Compacted rows enter an --all / --state archived|dropped listing only
        \\  through a selective filter (--decision or a positive term); `list --all`
        \\  alone never lists them, so a term can ADD rows. A term matches a compacted
        \\  row on its title or its stored final body (read on demand from
        \\  tombstone-bodies.jsonl, only then; tags are never kept, so --in tags
        \\  matches none). Without --all or such a --state they stay out.
        \\  With --arc, a tail line reports the arc's COMPACTED members by count and
        \\  points at `trk tree <arc>`, which names them. `list` already shows closed
        \\  work (done/submitted), and `compact` deletes the `in` edge along with the
        \\  member it collects — so without this a fully-built, graduated arc lists
        \\  identically to one nobody ever sliced. In --json they arrive as extra rows
        \\  carrying \"compacted\": true (an array has nowhere to put a footer); filter
        \\  on that key for the live-only set. They pass the same filters as live rows:
        \\  a compacted member is completed work (hidden by default; shown by --all or
        \\  --state archived|dropped), and keeps no tags, so --tag drops it; it DOES keep
        \\  the decision flag, ruled_by and cites, so --decision admits a compacted
        \\  decision (its JSON row carries them); search terms match its title (and, under --all or
        \\  --state archived|dropped, its stored body).
        \\  --decision with --all or --state archived|dropped also lists compacted
        \\  decisions outside any --arc, as compacted rows (text lines prefixed
        \\  `compacted:`); plain --decision (open by default) never does. `next` and docs/TODO.md deliberately do
        \\  NOT report them: `next` is a ready frontier, and TODO.md projects only
        \\  not-yet-built work.
        \\  --fields <k>[,<k>] ... (repeatable): the opt-in compact --json row, only the
        \\  named keys in the row's own order; needs --json, refused with --count.
        \\  Compacted rows honour it and always keep `compacted`. Over MCP: `fields`.
        \\  An unknown key is a usage error that lists the valid ones (show-only keys
        \\  such as `query`/`resolution` are not valid here). In --json a row's
        \\  `priority` is the stored rank, `null` when unset (never 0, which reads as
        \\  highest); `effective_priority` is the rank it sorts at.
        \\  --kind task|decision|arc (repeatable, or comma-separated) keeps only that
        \\  nature: task = neither an arc root nor a decision, decision = a declared
        \\  decision, arc = an arc root (nested roots inside --arc are arcs). A
        \\  compacted row keeps the decision flag but not the arc-root flag, so it
        \\  is a decision if flagged and otherwise a task.
        \\  --count prints ONLY the number of matching rows as a bare integer, with
        \\  or without --json (and over MCP). It honours every other filter and ignores --limit and
        \\  --offset: the whole match. It counts exactly the rows `--json` would
        \\  list, compacted rows included, and prints no footer or "(no matching
        \\  tasks)". Open work and decisions, no arc roots:
        \\    trk list --state open --kind task,decision --count
        \\  --holder <h> keeps only tasks LEASED (state claimed) by exactly <h>, compared
        \\  exactly (case-sensitive, no prefix). --priority unset|set|<lo>..<hi> filters
        \\  by rank: `unset` = stored rank never set, `set` = stored rank set (both test
        \\  the STORED value, so a task lifted by a waiter still counts as unset); a
        \\  range is INCLUSIVE, either end may be omitted (`..10`, `50..`), and tests
        \\  the EFFECTIVE rank (the number rows are ordered by: unset = 100, lifted =
        \\  the lifted value), so `50..150` includes unset tasks. A bad value or an
        \\  empty range (lo > hi, or `..`) is a usage error.
        \\  --count-by state|tag|arc|holder|rank counts exactly the rows --count counts
        \\  (every filter honoured, --limit/--offset ignored), grouped: `key<TAB>n`
        \\  lines sorted by key and nothing else (stdout; `\\`, TAB and newline in a key
        \\  are written \\, \t, \n), or [{"key":..,"n":..}] under --json (key null
        \\  for no value). Mutually exclusive with --count. A task counts once per value of a
        \\  multi-valued key: once per tag and once per arc (arc key = the arc's short
        \\  id), so tag/arc sums can exceed --count; an untagged or arc-less task is
        \\  the empty key (a line starting with a tab; null in JSON). state, holder and
        \\  rank are single-valued and always sum to --count.
        \\  holder: the leaseholder, or the empty key for a task nobody holds. rank: the
        \\  EFFECTIVE rank number, so a lifted task groups with its numeric value;
        \\  `unset` only for a task displayed unset (stored unset AND not lifted); sorted
        \\  numbers, then `unset`, then the empty key. Compacted
        \\  rows (list --decision/--all/terms): state = its end state, arc = its
        \\  tombstone arcs, tag/holder/rank = the empty key. A compacted row has no lease and
        \\  no rank, so --holder and --priority exclude it.
        \\  e.g.  trk list --state open net           trk list --no-arc
        \\        trk list --holder lane-3             trk list --priority unset --count-by state
        \\        trk list --state submitted           (the awaiting-verification queue)
        \\        trk list --state claimed             (tasks currently leased)
        },
        .{ .name = "render", .run = &cmdRender, .session = false, .mutates = true, .exposure = .{ .tools = &render_tools }, .flags = &.{ "--out", "--brief", "--full" }, .text =
        \\trk render [--out <path>] [--brief | --full]
        \\  Write the TODO.md markdown projection. Destination precedence:
        \\  explicit --out > config render.out > stdout. Overwrites the target (it is
        \\  a generated projection with a do-not-edit header) — never hand-edit it.
        \\  A task shared by several arcs is listed in full (tags, docs, body) only
        \\  the first time; later listings link back to that anchor. A body that is
        \\  multi-line (or longer than one summary line) is folded into a
        \\  <details> disclosure — collapsed to its first line in any HTML view,
        \\  unchanged in the raw bytes. The header reports an arc-less drift count
        \\  every regeneration (`trk list --no-arc` for the list).
        \\  --brief: the outline form. Each arc is its title plus a one-line summary
        \\  of its body, each task its bullet plus a one-line summary (the first
        \\  non-blank line of its body, capped), no bodies and no <details>; read a
        \\  body with `trk show <id>`. Config `render.brief: true` makes it the
        \\  default (so the MCP `render` tool emits it too); --full overrides that.
        },
        .{ .name = "tree", .run = &cmdTree, .exposure = .{ .tools = &tree_tools }, .flags = &.{"--json"}, .text =
        \\trk tree [<arc-or-task>] [--json]
        \\  Print the ASCII prereq hierarchy rooted at an arc or task (prereqs nested
        \\  under their dependents; a shared prereq prints once, then "(seen)").
        \\  --json: nested {id,short,title,state,children}; a repeat carries "seen":true.
        \\  Every child carries "via":"in" (a direct member of the parent arc, with its
        \\  "seq") or "via":"needs" (a prereq). Every arc node carries the store's own
        \\  facts: "arc":true, "standing", "drained", "progress":{"done","total"} (direct
        \\  non-parked members), "compacted_count" (graduated member count) and "parents"
        \\  (arcs holding it by a direct `in`); front ends need not re-derive them. A
        \\  claimed arc also carries "holder".
        \\  NO id: the whole arc FOREST in one load. Roots are the arcs no other arc
        \\  holds by a direct `in` (reaching one through `needs` does not nest it);
        \\  nested arcs expand under their parent by `in`. An arc caught in an `in` cycle
        \\  with no root is surfaced as a root (its lowest cycle member, never a
        \\  descendant), the back edge marked seen. Closed arcs are included, as in
        \\  `tree <id>`. --json: {"roots":[nodes]}; a prereq edge to an arc is a
        \\  "seen":true reference meaning "expanded elsewhere in this output, find it by
        \\  id" (text: "(↑ seen)" if already printed, "(↓ below)" if still to come).
        \\  Each arc expands exactly once; a task expands once per arc, so a member that
        \\  is also another arc's prereq still shows its prereqs under its own arc, and
        \\  "seen" on a task means a repeat within that same arc's expansion.
        \\  Nodes that are decisions carry "decision":true (here and in `tree <id>`).
        \\  A task that is both an `in` member and a prereq appears once, as via "in".
        \\  GRADUATED MEMBERS ARE REPORTED, NOT OMITTED: `compact` deletes an `in` edge
        \\  along with its collected member, so an arc that was fully built and
        \\  compacted would otherwise render as a bare one-line tree — identical to one
        \\  that was never sliced. Any member found in the tombstone index is listed
        \\  under a `compacted members (N)` heading (root "compacted_members" in --json,
        \\  always present, possibly empty). An arc with no graduated members still
        \\  renders with no such block — except in a store with NO tombstone index at
        \\  all, where the absence is unreadable and a one-line note says to run
        \\  `trk tombstones --rebuild` instead.
        \\  A COMPACTED root gets `show`'s answer, not "no task matches": the record
        \\  plus its graduated members, exit 2 (live 0 / compacted 2 / absent 1).
        },
        .{ .name = "compact", .run = &cmdCompact, .session = false, .mutates = true, .exposure = .{ .tools = &compact_tools }, .flags = &.{"--dry-run"}, .text =
        \\trk compact [--dry-run]
        \\  Rewrite the snapshot + truncate the log, physically GC'ing archived/dropped
        \\  tasks. Orchestrator-only (rewrites the whole snapshot — the merge flashpoint).
        \\  A GHOST id (one the log carries events for but no `add` anywhere) is GC'd
        \\  too, and its log lines are moved to .tracker/quarantine.jsonl first — it is
        \\  not a task, and writing it out would promote a nameless husk into a real
        \\  one. Reported by id, never silent. Warns (stderr) if .tracker/.gitattributes
        \\  is missing a pin — this is the verb that creates the two files that must
        \\  never be union-merged. Before rewriting, copies the pre-compact
        \\  snapshot/log into .tracker/backup/<epoch>/ and evicts down to
        \\  config's compact.backup_retain (default 10) — ignored by
        \\  .tracker/.gitignore so it never becomes an untracked stray. Never
        \\  compact while fan-out worktrees are in flight.
        \\  --dry-run: NAME every task this run would collect — id, short, why — and
        \\  write nothing. Same `collectableRows` the real run uses, never a second
        \\  implementation that could disagree with it. Use it when anything OUTSIDE
        \\  the tracker cites task ids (a registry column, a source comment, a design
        \\  doc): a tombstone keeps the id, title and end state, but NOT the body, and
        \\  trk cannot see external citations to check them for you.
        \\  e.g.  trk compact --dry-run
        },
        .{ .name = "archive", .run = &cmdArchive, .mutates = true, .exposure = .{ .tools = &archive_tools }, .flags = &.{ "--out", "--dry-run", "--arc", "--tag", "--word", "--landed" }, .value_flags = &.{ "--out", "--arc", "--tag", "--word", "--landed" }, .removed_flags = &.{ "--gate", "--gate-at" }, .text =
        \\trk archive [<term> | --word <term> ...] [--arc <id>] [--tag <t>] [--out <path>]
        \\            [--landed <sha>] [--dry-run]
        \\  Graduate DONE tasks to changelog bullets (--out > config archive.out >
        \\  stdout), then flip each to `archived` so it leaves every view (structural
        \\  dedup — re-running finds nothing). A file target is APPENDED to under a
        \\  `## YYYY-MM-DD` run heading, never truncated. --dry-run previews on
        \\  stdout without flipping (and never touches the file).
        \\  --landed <sha> names the commit every archived task had landed by: the
        \\  heading reads `landed at <sha>` and no task waits, since `done` already
        \\  means merged. (`--gate`/`--gate-at` and the
        \\  `archive.require_gate` config key were removed; --landed is the entry.)
        \\  NO DECISION GUARD, and none is needed: archive used to grep every closing
        \\  body for markers and refuse the run, because a fork living in prose died
        \\  the moment its task went `archived`. A fork is now its own node
        \\  (`trk decision`), so archiving the task that raised it cannot bury it.
        \\  For prose written before that existed, `trk migrate-decisions` scans for
        \\  the old markers once and reports them to file as real decisions.
        \\  A ruled DECISION graduates like any other finished task, and its entry
        \\  carries the RULING from its body, not just the question in its title —
        \\  that record is why the node is disposable afterwards. Set
        \\  archive.decisions_out in .tracker/config.json to send rulings to their own
        \\  file (routed on the task's NATURE, so nothing needs tagging); unset, they
        \\  go wherever ordinary work goes.
        \\  The <term> slot is a SEARCH filter, not a task to archive: a bare
        \\  id-shaped token there is a hard error, because it would match nothing and
        \\  report an empty run.
        \\  e.g.  trk archive                      trk archive --arc 01KVX4K0 --dry-run
        },
        .{ .name = "config", .run = &cmdConfig, .session = false, .mutating_subcommands = &.{ "set", "unset" }, .subcommands = &.{ "set", "unset" }, .exposure = .{ .cli_only = "changes the repo's own policy, which an agent's tracker writes never need" }, .text =
        \\trk config set <key> <json-value>   set one dotted key in .tracker/config.json
        \\trk config unset <key>              remove it (a no-op when absent)
        \\  The sanctioned way to change the config: the file is never hand-edited.
        \\  <key> is dotted (`archive.out`); missing parent objects are
        \\  created. <json-value> is JSON text, so a string is quoted:
        \\  `trk config set archive.out '"docs/CHANGELOG.md"'`. The whole file is
        \\  rewritten atomically with two-space indentation, key order kept.
        \\  e.g.  trk config unset archive.out
        },
        .{ .name = "doc", .run = &cmdDoc, .mutating_subcommands = &.{ "set", "unset" }, .subcommands = &.{ "set", "unset", "list", "resolve" }, .exposure = .{ .tools = &doc_tools }, .text =
        \\trk doc set <doc_id> <path>   register/update a doc_id -> repo-relative path
        \\                              (an empty path and a doc_id containing '#' are refused)
        \\trk doc unset <doc_id>        unregister a doc_id (idempotent; refs fall back
        \\                              to the raw doc_id until it is re-set)
        \\trk doc list                  print all registered doc_id -> path mappings
        \\trk doc resolve <doc_id>      print the path for a doc_id
        \\  The registry backs the --doc/--add-doc design pointers on add/edit.
        },
        .{ .name = "show", .run = &cmdShow, .exposure = .{ .tools = &show_tools }, .flags = &.{ "--body", "--json", "--head", "--tail", "--match", "--context", "--ids", "--id", "--fields" }, .text =
        \\trk show <id>... | --ids - [--body | --json] [--head <n> | --tail <n> | --match <term> [--context <n>]]
        \\         [--fields <k>[,<k>] ...]
        \\  Full detail for one task: body, state, priority, tags, prereqs,
        \\  dependents, arc memberships, and doc pointers. Ids accept any unique prefix.
        \\  --json emits the same facts as one object.
        \\  SEVERAL ids, `--ids -` (ids on stdin, one per line, one store load; an empty
        \\  stdin is an empty answer, exit 0; a flag-shaped line is an absent row) or `--id <id>` (repeatable; forces this
        \\  form even for one id — what the MCP `ids` array uses) is the RESOLUTION form: every id is a row with its own verdict, in argument order,
        \\  and a miss never aborts the rest. Text: a `==> <id> <==` block per id (the
        \\  full view, the COMPACTED record, `absent: ...`, or `ambiguous: ...` followed
        \\  by its candidates). --json: ONE ARRAY, each row carrying `query` (the id as
        \\  given) and `resolution`: `live` (the usual object: state, decision?, arc?,
        \\  holder?, ...), `compacted` (the tombstone object, `compacted:true`),
        \\  `absent` (nothing else), or `ambiguous` (+ `candidates`: id, short, title,
        \\  compacted?). A single id stays a bare object with no `resolution`.
        \\  Exit, several ids: 0 when every id resolved (live OR compacted), 1 when any
        \\  is absent or ambiguous (the summary goes to stderr), 3 only when trk could
        \\  not operate (e.g. the store would not load, or stdin could not be read). A
        \\  single id keeps 0 live / 2
        \\  compacted / 1 unknown.
        \\  --head <n> / --tail <n> print only the first / last n LINES of each body
        \\  (not characters; n >= 1; a sliced body is whole lines, so it loses its
        \\  trailing newline/CR even when nothing is cut) with a marker saying how many lines were elided
        \\  (`[... N more line(s) elided]` / `[... N earlier line(s) elided]`); in --json
        \\  the body is the kept lines and `body_elided` the count cut (present only when
        \\  something was). --match <term> [--context <n>] keeps the PARAGRAPHS (blank-
        \\  line separated) containing the term, case-insensitive, widened by n lines
        \\  each side (default 0; overlapping runs merge): text `  <line>: <text>` runs
        \\  separated by `  --`; --json `body` is the runs joined by `\n--\n` and
        \\  `body_match` lists {line,text} per run. The three slices are mutually
        \\  exclusive and apply to compacted bodies too.
        \\  --fields <k>[,<k>] ... (repeatable; needs --json) narrows each row to the named
        \\  keys, in the row's own order (a compacted row keeps `compacted`; `query` and
        \\  `resolution` are always there). `rank` is the one virtual key: the effective
        \\  rank as the list rows print it (`unset`, `N`, or `N^`); `arc` is the arc-root
        \\  flag and `arcs` the memberships. The same vocabulary as list/next; an unknown
        \\  key is a usage error naming the valid ones.
        \\  `priority` in --json is null when unset (never 0: 0 reads as highest); the
        \\  rank an unset task sorts at is `effective_priority`.
        \\  --body is one task's raw bytes for an edit round-trip, so it refuses several
        \\  ids, --ids, --fields and the slices (a marker or a concatenation would be
        \\  written back into a task).
        \\  A COMPACTED id (exit 2) prints its stored final body under the COMPACTED
        \\  header, `--json` carries it as "body" (null if none), and `--body` prints
        \\  it and still exits 2. With none recorded (see `trk tombstones --rebuild`)
        \\  the header says so and `--body` prints nothing on stdout. Compacted ids
        \\  are read-only: edit/state refuse them.
        \\  --body prints ONLY the raw body bytes (no header, no indent) — the safe
        \\  read half of an edit round-trip — pipe it back with `--replace-body -`:
        \\  trk show <id> --body | trk edit <id> --replace-body -
        \\  (`trk edit <id> --body "$(trk show <id> --body)"` also works, but the
        \\  shell eats ALL trailing newlines and the arg is length-capped)
        },
        .{ .name = "edit", .run = &cmdEdit, .mutates = true, .exposure = .{ .tools = &edit_tools }, .flags = &.{ "--title", "--replace-body", "--append-body", "--add-doc", "--rm-doc", "--add-tag", "--rm-tag", "--priority" }, .text =
        \\trk edit <id> [--title <s>] [--replace-body <s|->] [--append-body <s|->]
        \\        [--add-tag <t> ...] [--rm-tag <t> ...]
        \\        [--add-doc <doc_id[#section]> ...] [--rm-doc <doc_id> ...] [--priority <n>]
        \\  Modify an existing task in place.
        \\  BODY EDITS NAME THEIR DIRECTION — there is no `--body`, and passing it is a
        \\  hard error, not a warning:
        \\    --replace-body <s>  overwrite the whole body. Warns if the new bytes are
        \\                        IDENTICAL to the current ones (the write "succeeded"
        \\                        while adding nothing — a real and repeated failure).
        \\    --append-body <s>   add to the body, keeping what is there, separated by a
        \\                        blank line. Reads the current body through trk's own
        \\                        log+snapshot fold — the half an external
        \\                        read-modify-write CANNOT do correctly, because a body
        \\                        last written before the newest `compact` lives only in
        \\                        snapshot.jsonl and a log-only helper sees it as empty.
        \\  Either takes `-` to read from STDIN (exactly one trailing newline trimmed, so
        \\  `trk show <id> --body | trk edit <id> --replace-body -` is byte-stable; without
        \\  a pipe, or on empty stdin, it refuses rather than blanking the body).
        \\  --rm-doc removes a doc-ref by doc id — the inverse of --add-doc, and the fix
        \\  for a typo'd ref. A `#section` suffix is accepted and ignored: one --rm-doc
        \\  clears every ref to that doc. No-op (and says so) if the ref is absent.
        \\  --priority: int, LOWER SORTS FIRST, and unset ranks 100 — `--priority 10`
        \\  raises, `--priority 500` sinks (an open waiter that `needs` it can still
        \\  lift it), `--priority 0` restores the default rank.
        \\  `--add-tag arc:<slug>` is a DEPRECATED way to mark an arc (still honored,
        \\  but warns) — use `trk arc <id>` instead.
        \\  e.g.  trk edit 01KX6H --replace-body "revised plan" --add-tag tooling
        \\        trk edit 01KX6H --append-body "2026-08-23: reproduced on main."
        \\        trk edit 01KX6H --rm-doc none
        },
        .{ .name = "rule", .run = &cmdRule, .mutates = true, .exposure = .{ .tools = &rule_tools }, .flags = &.{ "--by", "--cites", "--stamp" }, .text =
        \\trk rule <id> <ruling text|-> [--by scott|rec-bot] [--cites <id|doc#section>]...
        \\trk rule --stamp <id> --by scott|rec-bot [--cites <id|doc#section>]...
        \\  Record the answer to a DECISION and close it, atomically: appends the
        \\  ruling to the decision's body and sets it `done`. `-` reads the ruling
        \\  from stdin.
        \\  Closing is the point, not a side effect: `done` satisfies a prereq, so
        \\  every task wired `--blocks` on this fork becomes eligible the moment it is
        \\  answered — with no second command to forget. The tasks it released are
        \\  named in the output.
        \\  It does NOT clear the decision declaration. Declaration is NATURE, like
        \\  arc-ness: an arc stays an arc once done, and a ruled decision stays a
        \\  decision. Clearing it would turn the answered question back into an
        \\  ordinary open task and `next` would hand it out as work to go build.
        \\  REFUSES on a task that is not a declared decision — `rule` is the resolver
        \\  for forks, not a way to close work on the strength of a note; use
        \\  `trk edit <id> --append-body` for that. Refuses on an already-ruled one too.
        \\  --by records WHO ruled as a field on the ruling, not prose: `--by scott` is
        \\  the orchestrator entering his answer; `--by rec-bot --cites <id|doc#section>`
        \\  is a closure by citation, where each cite is a RULED decision (any unique
        \\  prefix; stored full-length) or a doc citation (contains `#` or `.`, taken
        \\  as given). `--cites` repeats, and is required with rec-bot and refused with
        \\  scott or without --by. Without --by the ruling reads as unknown provenance
        \\  (every ruling made before the field existed) — never an error. `show` and
        \\  `--json` expose `ruled_by` and `cites`; `trk provenance` walks the chain.
        \\  --stamp backfills `by` on a decision ALREADY ruled without one (every ruling
        \\  made before the field existed): writes the provenance field only, takes no
        \\  ruling text, leaves body and state untouched, and refuses a decision that
        \\  already records a `by` (a recorded author is never rewritten) or is not
        \\  ruled. Same --by/--cites validation as a live ruling. It is the orchestrator
        \\  asserting who ruled; use it only for rulings known to be his.
        \\  --stamp also takes a COMPACTED declared decision that was ruled: it appends a
        \\  tombstone-amend record carrying `by` (and cites) to tombstones.jsonl, folded into
        \\  `show`/`list`; same refusals, and nothing else about a compacted record changes.
        \\  --cites likewise accepts a compacted id whose tombstone shows a ruled decision;
        \\  a compacted dropped or non-decision id, and an unknown id, are refused by name.
        \\  e.g.  trk rule 01M2V2TSA "list --arc only; TODO.md stays forward-looking" --by scott
        \\        trk rule 01M2V2TSA "per the settled shape" --by rec-bot --cites 01M2VFV83 --cites issue-tracker.md#decisions
        },
        .{ .name = "provenance", .run = &cmdProvenance, .exposure = .{ .tools = &provenance_tools }, .flags = &.{ "--known", "--json" }, .text =
        \\trk provenance [<id>] [--known] [--json]
        \\  Which rulings have NO path back to Scott? Walks `cites` from each ruled
        \\  decision until every leaf is a `--by scott` ruling or a doc citation (taken
        \\  as given; trk cannot judge a doc). A ruling is reported when it has no `by`
        \\  (unknown — every ruling made before `rule --by` existed), an unrecognized
        \\  `by`, a rec-bot ruling citing nothing, a cite to a task that is missing or
        \\  not a ruled decision, or a cite loop. The report names the ruling where the
        \\  chain broke and the cite that led there.
        \\  With <id>: that one ruling, traced or not. --known hides every ruling whose
        \\  only failure is an unrecorded `by`, at ANY depth of the chain (a legacy
        \\  leaf is unknown, not broken), leaving only rulings with a genuinely broken
        \\  link (the form for a lint). A broken link anywhere still reports, even
        \\  beside a legacy leaf. `trk rule --stamp` backfills a legacy `by`. --json: an array of {id, short, title, by, traced, reason,
        \\  at, at_short, cite}; reason/at/cite are null when traced.
        \\  Exits nonzero iff it reported at least one ruling.
        \\  e.g.  trk provenance --known
        },
        .{ .name = "log", .run = &cmdLog, .exposure = .{ .tools = &log_tools }, .flags = &.{ "--limit", "--json", "--since", "--op" }, .text =
        \\trk log [<id>] [--limit <n>] [--since <time>] [--op <op>]... [--json]
        \\  Event history, most-recent-last: the whole log, or one task's events.
        \\  --since <time>: only events with ts >= time (inclusive: an event stamped
        \\  exactly at <time> is shown). <time> is epoch milliseconds (11+ digits) or UTC
        \\  YYYY-MM-DD[THH:MM:SS[Z]] (calendar-checked). Events with no timestamp (ts 0:
        \\  everything `compact` folded into snapshot.jsonl, plus legacy lines) are
        \\  EXCLUDED, so the answer is a lower bound: history before the last compact
        \\  is in git. A stderr line counts the excluded events (stdout stays clean).
        \\  --op <op>: only events of this wire op name (setState, add, setRuling, ...);
        \\  repeatable, any match passes. An unknown op is refused, naming a near miss
        \\  or, when none is close, listing the valid ops.
        \\  --limit applies last, after the other filters.
        \\  --json: an array of {ts,op,task_id,summary}.
        },
        .{ .name = "version", .run = &cmdVersion, .store_free = true, .exposure = .{ .tools = &version_tools }, .flags = &.{"--json"}, .text =
        \\trk version [--json]
        \\  The build's identity and this CLI's surface, for a caller that must know
        \\  whether the installed binary has a feature. Needs no .tracker/. `trk
        \\  --version` is an alias. Text: the commit, then the verbs. --json: {commit,
        \\  committed, verbs: [...], flags: {verb: [flag, ...]}, subcommands: {...}}, where verbs and flags
        \\  come from the same table dispatch and `--help` read, so they cannot drift
        \\  from what this binary accepts. commit is the 12-hex git HEAD at build time,
        \\  `-dirty` suffixed when tracked files differed; `committed` is that commit's
        \\  committer time (ISO 8601), not the wall clock, so one commit builds one
        \\  binary. Both are "unknown" when the build had no git. The field is named
        \\  `committed` (not `built`, as first filed) because that is what it holds.
        \\  subcommands: {verb: [...]} for the verbs that have them (`config set`).
        \\  e.g.  trk version --json
        },
        .{ .name = "stale", .run = &cmdStale, .exposure = .{ .tools = &stale_tools }, .flags = &.{"--json"}, .text =
        \\trk stale [--json]
        \\  Cross-reference: which OPEN tasks have their id cited in a LANDED commit
        \\  (this branch's `git log` ancestry, decorations off — deliberately NOT
        \\  `--all`, which would count unmerged worktree-branch commits as landed)
        \\  but were never closed? Matches by exact token (full id or displayed short
        \\  id) in a commit's subject or body, not raw substring. Leased (`claimed`)
        \\  tasks are included: a landed citation on a task still held means its lane
        \\  merged without submitting. `submitted` tasks are excluded (already in the
        \\  awaiting-verification queue — see `trk state --help`). Runs `git` against
        \\  the store root (the repo housing `.tracker/`, which may differ from where
        \\  `trk` itself lives).
        \\  The text form lists tasks cited in a commit SUBJECT (a body mention alone
        \\  is too weak to nag about). --json is the full picture from the same single
        \\  git pass: an array of {id, short, state, commits: [{sha, subject,
        \\  in_subject}]} covering every open/claimed task cited in a subject OR body,
        \\  [] when none. commits lists each citing commit once, newest first, with
        \\  the full sha; in_subject is true when the id is in the subject line (also
        \\  when it is in the body too). The text set is exactly the rows with some
        \\  in_subject:true commit. Reading the commit wording is the caller's job.
        \\  e.g.  trk stale
        },
        .{ .name = "lint", .run = &cmdLint, .exposure = .{ .tools = &lint_tools }, .flags = &.{"--json"}, .text =
        \\trk lint [--json]
        \\  Store lint; the one check today is PRIORITY INVERSIONS (01M79YH0G): every
        \\  edge where a task that waits on a prereq outranks it (a lower number),
        \\  so the prereq is hidden behind unrelated work in `trk next`. `next` and
        \\  `list` already order by EFFECTIVE priority, so nothing is misordered;
        \\  this names the stored ranks a hand re-rank would fix, each as
        \\  `prereq <short> (rank N)  <- waited on by <short> (rank M)`. The
        \\  waiter's rank is its effective one, so a chain A(2) -> B(unset) ->
        \\  C(442) reports both edges at once. Only unfinished prereqs count, and
        \\  only open/blocked/claimed/submitted waiters that are not arc roots
        \\  (a root's rank orders arcs and lifts nothing).
        \\  --json: an array of {prereq, prereq_short, prereq_rank, waiter,
        \\  waiter_short, waiter_rank} (ranks effective: unset = 100).
        \\  Read-only. Exits nonzero iff it found at least one inversion.
        \\  e.g.  trk lint
        },
        .{ .name = "stale-rulings", .run = &cmdStaleRulings, .exposure = .{ .cli_only = "an audit report the orchestrator runs on demand, not an agent tracker call" }, .flags = &.{"--json"}, .text =
        \\trk stale-rulings [--json]
        \\  Cross-reference: which OPEN/BLOCKED/CLAIMED task RAISES a decision that
        \\  is now RULED (done/archived) but has not touched its own BODY since?
        \\  `trk rule` appends the ruling and closes the decision (see `trk rule
        \\  --help`); it does NOTHING to the task that raised it, so the raiser can
        \\  keep advertising an already-answered question — to `next`, `list`,
        \\  TODO.md, a dispatcher, a compaction summary — none of which follow the
        \\  `raises` pointer to the ruling (01M31D03S, measured on 01M2GTWS2 /
        \\  01M2VMXA0C).
        \\  STRUCTURAL, not textual: the join is `Store.raisersOf` (tombstone-
        \\  correct) plus each side's own event TIMESTAMP, read off the raw
        \\  `model.Event` payload in `.tracker/snapshot.jsonl` + `log.jsonl` — never
        \\  a scan of body/title TEXT. A raiser is flagged unless its most recent
        \\  body write (`setBody`/`appendBody`) ts is STRICTLY AFTER the decision's
        \\  `setState -> done` ts (a tie, or no body write at all, flags it). Deliberately BODY-only, not
        \\  "body or title": measured on the carrier this check exists for, a
        \\  title-only edit written 23h after the ruling still left the actual
        \\  question unreconciled, so a title-inclusive form would have missed the
        \\  exact case that motivated this check.
        \\  KNOWN LIMITATION: this is a proxy, not a content check — ANY body edit
        \\  after the ruling clears the flag, including one that never mentions it.
        \\  A fully sound check needs an explicit reconciliation event; this reads
        \\  what the store has today rather than adding one (see 01M31D03S).
        \\  After a `compact` most per-event times are gone, but the snapshot keeps
        \\  the exact ts of each non-open task's last state transition and of each
        \\  task's last body write, so post-compact results are exact. The only
        \\  imprecision left is a snapshot written before those were kept. With no
        \\  body write ts, the raiser's watermark (newest event ts folded) stands
        \\  in and any later non-body edit moves it, so such a raiser can read
        \\  reconciled when it is not (a missed flag). With no ruling ts, the
        \\  DECISION's watermark stands in and any later edit to the decision can
        \\  flag a reconciled raiser (a false flag). Both correct themselves at
        \\  the next compact.
        \\  --json: an array of {raiser, raiser_short, decision, decision_short,
        \\  ruled_ts, body_ts}.
        \\  Exits nonzero iff it found at least one stale raiser.
        \\  e.g.  trk stale-rulings
        },
        .{ .name = "lost-appends", .run = &cmdLostAppends, .exposure = .{ .cli_only = "a retroactive audit of the log the orchestrator runs on demand, not an agent tracker call" }, .flags = &.{"--json"}, .text =
        \\trk lost-appends [--json]
        \\  Body text a later whole-body write silently discarded (01M32AHNQ). Until
        \\  `--append-body` wrote a delta (`appendBody`), it wrote base+text as a
        \\  WHOLE body, and whole bodies are last-writer-wins: two worktrees that
        \\  appended to the same base each kept only their own text once merged.
        \\  The writes are all still in the log; only the fold lost one.
        \\  Replays each task's body writes in fold order and reports every write
        \\  that extended an earlier body while dropping what the write before it
        \\  had added — with the dropped TEXT, so it can be put back
        \\  (`trk edit <id> --append-body -`). Text already back in the live body
        \\  is not reported.
        \\  Limits: onto an EMPTY body a clobber and a deliberate --replace-body are
        \\  the same bytes, so those are never flagged; a --replace-body that kept an
        \\  older body as its prefix and dropped the rest IS flagged (the text did
        \\  leave the body; whether that was meant is yours to judge); history a
        \\  `compact` folded into the snapshot is out of reach.
        \\  --json: an array of {id, short, lost_ts, clobber_ts, text}.
        \\  Exits nonzero iff it found at least one.
        \\  e.g.  trk lost-appends
        },
        .{ .name = "tombstones", .run = &cmdTombstones, .session = false, .mutating_flags = &.{"--rebuild"}, .exposure = .{ .tools = &tombstones_tools }, .flags = &.{ "--rebuild", "--verify", "--json" }, .text =
        \\trk tombstones [--rebuild | --verify] [--json]
        \\  The index of tasks `trk compact` physically GC'd (.tracker/tombstones.jsonl).
        \\  Compaction is the only thing that destroys an id: the task, its title and
        \\  its edges leave every file under .tracker/, and without this index
        \\  `trk show <that id>` answers "no task matches" — byte-identical to the
        \\  answer for an id that NEVER existed. Those are opposite facts, and the
        \\  wrong one invites someone to "fix" a citation that was correct.
        \\  With the index, `trk show` resolves a compacted id and says COMPACTED,
        \\  exiting 2 (0 = live, 2 = compacted, 1 = no such id), with the task's final
        \\  body, which `compact` writes to the sibling .tracker/tombstone-bodies.jsonl
        \\  (kept out of the index so no ordinary command parses it; only `show` reads it).
        \\  No flags: list every tombstone (id, short, why it left, title).
        \\  --rebuild: RECOVER tombstones for ids compacted BEFORE this index existed,
        \\  by replaying .tracker/log.jsonl's full git history (`git log --all -p`) and
        \\  entombing every id it ever carried that is neither live nor already
        \\  recorded — every id ANY event names (an edge's both endpoints included),
        \\  not just the ones that happen to carry a title. That is the method
        \\  scripts/dangling-tracker-id-lint.sh uses to tell historical from
        \\  dangling — run ONCE and persisted, instead of per query: measured on a
        \\  10,574-commit repo it is ~31s and ~162MB of diff, which is fine for a
        \\  one-shot migration and is exactly why `show` cannot do it live.
        \\  It also recovers ARC MEMBERSHIPS from the `in`/`unin` events in the same
        \\  history (a member iff some `in` survives with no `unin` for the pair) —
        \\  without them `trk tree <arc>` prints no compacted-members block for
        \\  anything compacted before the index existed, which is the same silence
        \\  that block exists to end.
        \\  It also recovers `decision`/`ruled_by`/`cites` (declare + newest `setRuling`
        \\  in that history), which `compact` itself now records; a src=compact row that
        \\  predates them gets only those fields grafted on, nothing else changes.
        \\  Idempotent (an id already entombed is skipped); it never touches the
        \\  log, the snapshot, or any live task. Recovered rows are marked
        \\  src=git-history and carry no collection time. The ONE exception to
        \\  "already entombed is skipped": a row that strictly IMPROVES an existing
        \\  recovered record — memberships where it had none — is re-appended and
        \\  supersedes it, so a fix to the reconstruction reaches a store that
        \\  already ran the old one. A src=compact record is never overwritten.
        \\  --rebuild also backfills BODIES from the same history for every tombstoned
        \\  id with no body line yet: setBody/appendBody events folded in ts order (latest
        \\  setBody is the base, later appends go on top), appended to the bodies file.
        \\  --verify: the STANDING CHECK — same git-history walk as --rebuild, but
        \\  asserts (never repairs) that every id it finds is either live or already
        \\  entombed. Exits nonzero and lists the gap if not — the check
        \\  `--rebuild`'s own "N recorded" count cannot give you, because a count is
        \\  coverage of what it found, not proof it found everything. Read-only,
        \\  same cost as --rebuild; not for routine/per-commit use.
        \\  e.g.  trk tombstones           trk tombstones --rebuild
        \\        trk tombstones --verify
        },
        .{ .name = "mcp-serve", .run = &cmdMcpServe, .store_free = true, .exposure = .{ .cli_only = "the server itself" }, .text =
        \\trk mcp-serve
        \\  Serve trk as an MCP server: JSON-RPC 2.0, one message per line, on
        \\  stdin/stdout. Every verb above except @cli-only-verbs@
        \\  is a tool of the same name (`doc` is doc_set, doc_unset,
        \\  doc_list, doc_resolve) with typed parameters, running the same code as
        \\  the CLI verb. show/list/next/tree/log return JSON.
        \\  A reply is at most 12 MiB on the wire: Claude Code drops a stdio server
        \\  that writes 16 MB in one message. A call whose answer would pass that is
        \\  REFUSED with an error result naming the row count, the size and the
        \\  tool's narrowing arguments (never truncated: a cut-off search reads as
        \\  "nothing found"); a writing tool's write has still landed, and it says so.
        \\  Every tool takes a REQUIRED `tree`: "main" (the main checkout of the repo
        \\  the server was started in) or the path of one of that repo's linked git
        \\  worktrees. Anything else is refused. The store is re-read on every call.
        \\  TRK_READONLY in the server's environment refuses every writing tool.
        \\  Arguments after mcp-serve are refused (only --help is accepted).
        \\  Register it for Claude Code in .mcp.json:
        \\    {"mcpServers": {"trk": {"command": "trk", "args": ["mcp-serve"]}}}
        },
    };

    /// `verb_table` with the one generated help sentence filled in: `mcp-serve`
    /// names the CLI-only verbs, read from each verb's `exposure`, so the list
    /// cannot drift from the table (it once omitted four).
    fn withGeneratedHelp(comptime raw: []const Verb) [raw.len]Verb {
        comptime {
            @setEvalBranchQuota(100_000);
            var names: []const u8 = "";
            var count: usize = 0;
            for (raw) |v| {
                if (v.exposure == .cli_only) count += 1;
            }
            var seen: usize = 0;
            for (raw) |v| {
                if (v.exposure != .cli_only) continue;
                seen += 1;
                names = names ++ switch (seen) {
                    1 => "",
                    count => if (count == 2) " and " else ", and ",
                    else => ", ",
                } ++ v.name;
            }
            var out: [raw.len]Verb = raw[0..].*;
            const marker = "@cli-only-verbs@";
            for (&out) |*v| {
                if (v.run != &cmdMcpServe) continue;
                const at = std.mem.indexOf(u8, v.text, marker) orelse @compileError("mcp-serve help lost its " ++ marker ++ " marker");
                v.text = v.text[0..at] ++ names ++ v.text[at + marker.len ..];
            }
            return out;
        }
    }

    // An MCP integer or boolean parameter is passed as `<flag> <value>` /
    // `<flag>`; with no flag there is nothing to pass. `mcp.zig` unwraps
    // `Param.flag` for those kinds, so a table that broke this would otherwise
    // be a runtime panic.
    comptime {
        for (verbs) |v| for (v.exposure.toolList()) |t| for (t.params) |prm| {
            if ((prm.kind == .integer or prm.kind == .boolean) and prm.flag == null)
                @compileError("MCP tool " ++ t.name ++ ": " ++ @tagName(prm.kind) ++ " param '" ++ prm.name ++ "' needs a flag");
        };
    }

    // ----------------------------------------------------------- MCP tool specs
    //
    // Parameters mirror each verb's parser; every `flag` must appear in that
    // verb's help text (asserted), so a renamed flag cannot leave a stale tool.
    // Positional string values beginning with `-` are refused by mcp.zig — the
    // verb parsers would read them as flags.

    const p_id = Param{ .name = "id", .kind = .string, .required = true, .desc = "Task id (any unique prefix)." };

    const add_tools = [_]Tool{.{ .name = "add", .params = &.{
        .{ .name = "title", .kind = .string, .required = true, .desc = "Task title." },
        .{ .name = "body", .kind = .string, .flag = "--body", .desc = "Task body." },
        .{ .name = "tag", .kind = .string_list, .flag = "--tag", .desc = "Tags." },
        .{ .name = "doc", .kind = .string_list, .flag = "--doc", .desc = "Doc refs, doc_id or doc_id#section." },
        .{ .name = "in", .kind = .string, .flag = "--in", .desc = "Add to this already-declared arc." },
        .{ .name = "seq", .kind = .integer, .flag = "--seq", .desc = "Arc sequence (with `in`)." },
        .{ .name = "arc", .kind = .boolean, .flag = "--arc", .desc = "Declare the new task an arc root." },
        .{ .name = "needs", .kind = .string_list, .flag = "--needs", .desc = "Prerequisite task ids." },
        .{ .name = "priority", .kind = .integer, .flag = "--priority", .desc = "Lower sorts first; 0 = unset." },
    } }};

    const dep_params = [_]Param{
        .{ .name = "needer", .kind = .string, .required = true, .desc = "The task that needs the prerequisite(s)." },
        .{ .name = "needs", .kind = .string_list, .flag = "--needs", .required = true, .desc = "Prerequisite task ids." },
    };
    const dep_tools = [_]Tool{.{ .name = "dep", .params = &dep_params }};
    const undep_tools = [_]Tool{.{ .name = "undep", .params = &dep_params }};

    const membership_params = [_]Param{
        .{ .name = "task", .kind = .string, .required = true, .desc = "The member task." },
        .{ .name = "arc", .kind = .string, .required = true, .desc = "The (declared) arc." },
    };
    const in_tools = [_]Tool{.{ .name = "in", .params = &(membership_params ++ [_]Param{
        .{ .name = "seq", .kind = .integer, .flag = "--seq", .desc = "Order within the arc; lower first." },
    }) }};
    const unin_tools = [_]Tool{.{ .name = "unin", .params = &membership_params }};

    const arc_tools = [_]Tool{.{ .name = "arc", .params = &.{
        p_id,
        .{ .name = "undo", .kind = .boolean, .flag = "--undo", .desc = "Retract (with `standing`: just the standing mark)." },
        .{ .name = "standing", .kind = .boolean, .flag = "--standing", .desc = "Mark a perpetual-category arc." },
    } }};

    const state_tools = [_]Tool{.{ .name = "state", .params = &.{
        .{ .name = "id", .kind = .string, .desc = "Task id (any unique prefix). Give `id`, `ids`, or both; at least one." },
        .{ .name = "ids", .kind = .string_list, .desc = "Several task ids, set all-or-nothing in one call: any refusal writes none and every reason is reported." },
        .{
            .name = "state",
            .kind = .choice,
            .required = true,
            .choices = &.{ "open", "claimed", "submitted", "done", "blocked", "dropped" },
            .desc = "claimed = the lease (needs holder); submitted = completion pending verification.",
        },
        .{ .name = "holder", .kind = .string, .flag = "--holder", .desc = "Lease holder; required for claimed, refused otherwise." },
    } }};

    const release_tools = [_]Tool{.{ .name = "release", .params = &.{
        .{ .name = "ids", .kind = .string_list, .desc = "Several task ids: release each one `holder` (then required) still holds, in one write. Not all-or-nothing: the others are reported and left alone; an error result if any is held by someone else or unknown." },
        .{ .name = "id", .kind = .string, .desc = "Release this task's lease." },
        .{ .name = "holder", .kind = .string, .flag = "--holder", .desc = "Alone: release every lease this holder has. With id: assert the holder. With ids: required." },
    } }};

    const p_arc_filter = Param{ .name = "arc", .kind = .string, .flag = "--arc", .desc = "Only this arc's members." };
    const p_not_tag = Param{ .name = "not_tag", .kind = .string_list, .flag = "--not-tag", .desc = "Exclude tasks carrying any of these tags." };
    const p_limit = Param{ .name = "limit", .kind = .integer, .flag = "--limit", .desc = "At most this many." };
    const p_term = Param{ .name = "term", .kind = .string_list, .flag = "--word", .desc = "Case-insensitive substrings over title+body+tags, ANDed." };
    const p_not_term = Param{ .name = "not_term", .kind = .string_list, .flag = "--not-word", .desc = "Exclude tasks whose title+body+tags contain any of these." };
    const p_offset = Param{ .name = "offset", .kind = .integer, .flag = "--offset", .desc = "Skip this many matching rows first (page with limit)." };
    const p_no_body = Param{ .name = "no_body", .kind = .boolean, .flag = "--no-body", .desc = "Omit bodies; each row carries body_len instead." };

    const p_in = Param{ .name = "in", .kind = .string_list, .flag = "--in", .desc = "Where terms match: title, body and/or tags (default all); scopes not_term too." };
    const p_any = Param{ .name = "any", .kind = .boolean, .flag = "--any", .desc = "OR the search terms instead of ANDing them." };
    const p_snippet = Param{ .name = "snippet", .kind = .integer, .flag = "--snippet", .desc = "Add a snippets array: excerpts of up to this many characters around each match (needs a term)." };
    const p_kind = Param{ .name = "kind", .kind = .string_list, .flag = "--kind", .desc = "Only this nature: task, decision or arc (task = neither arc root nor decision)." };
    const p_fields = Param{ .name = "fields", .kind = .string_list, .flag = "--fields", .desc = "Compact rows: only these keys, in the row's own order. Default is the full row. Valid: " ++ joinNames(&row_keys) ++ "." };
    const p_fields_show = Param{ .name = "fields", .kind = .string_list, .flag = "--fields", .desc = "Compact rows: only these keys, in the row's own order. Default is the full row. Valid: " ++ joinNames(&show_keys) ++ "." };
    const p_count = Param{ .name = "count", .kind = .boolean, .flag = "--count", .desc = "Return only the number of matching rows, a bare integer (ignores limit/offset)." };

    /// `--count-by`'s keys, derived from `CountKey` so the enum, the parser and
    /// the MCP schema share one source of truth.
    const count_by_choices = blk: {
        const names = @typeInfo(CountKey).@"enum".field_names;
        var a: [names.len][]const u8 = undefined;
        for (names, 0..) |n, i| a[i] = n;
        break :blk a;
    };
    const p_holder_filter = Param{ .name = "holder", .kind = .string, .flag = "--holder", .desc = "Only tasks leased by exactly this holder." };
    const p_priority = Param{ .name = "priority", .kind = .string, .flag = "--priority", .desc = "unset | set (stored rank), or an inclusive effective-rank range <lo>..<hi> (either end optional, e.g. ..10, 50..)." };
    const p_count_by = Param{ .name = "count_by", .kind = .choice, .flag = "--count-by", .choices = &count_by_choices, .desc = "Return [{key,n}] counts of the matching rows grouped by this key instead of rows (excludes count; ignores limit/offset)." };

    const p_next_tag = Param{ .name = "tag", .kind = .string_list, .flag = "--tag", .desc = "Only tasks carrying any of these tags; overrides a view's tags and lifts its exclusion of the same tag." };
    const p_view = Param{ .name = "view", .kind = .string, .flag = "--view", .desc = "A named selection from the repo's config (views.<name>.tags / not_tags); an unknown name is an error listing the configured ones." };
    const p_as_holder = Param{ .name = "as_holder", .kind = .string, .flag = "--as-holder", .desc = "With arc: that arc's members (nested included, roots and decisions excluded) that are open or leased to this holder, with the usual readiness rule." };
    const p_if_done = Param{ .name = "if_done", .kind = .string_list, .flag = "--if-done", .desc = "Hypothetical: treat these task ids as done (what would closing them unblock). Read-only." };
    const p_unheld = Param{ .name = "unheld", .kind = .boolean, .flag = "--unheld", .desc = "Drop every member of a held arc (one whose root is claimed): what a dispatcher other than the holder may hand out." };
    const next_tools = [_]Tool{.{ .name = "next", .argv = &.{"--json"}, .params = &.{ p_arc_filter, p_not_tag, p_limit, p_term, p_in, p_any, p_snippet, p_not_term, p_offset, p_no_body, p_kind, p_count, p_priority, p_fields, p_count_by, p_next_tag, p_view, p_as_holder, p_if_done, p_unheld } }};

    const list_tools = [_]Tool{.{ .name = "list", .argv = &.{"--json"}, .params = &.{
        p_arc_filter,
        .{ .name = "no_arc", .kind = .boolean, .flag = "--no-arc", .desc = "Only tasks in no arc." },
        .{ .name = "decision", .kind = .boolean, .flag = "--decision", .desc = "Only declared decisions (open ones by default)." },
        .{ .name = "all", .kind = .boolean, .flag = "--all", .desc = "Include completed states, which the default hides." },
        .{
            .name = "state",
            .kind = .choice,
            .flag = "--state",
            .choices = &.{ "open", "claimed", "submitted", "done", "blocked", "dropped", "archived" },
            .desc = "Only tasks in this state.",
        },
        .{ .name = "tag", .kind = .string, .flag = "--tag", .desc = "Only tasks carrying this tag." },
        p_not_tag,
        p_limit,
        p_term,
        p_in,
        p_any,
        p_snippet,
        p_not_term,
        p_offset,
        p_no_body,
        p_kind,
        p_count,
        p_fields,
        p_holder_filter,
        p_priority,
        p_count_by,
        p_unheld,
        .{ .name = "stale", .kind = .integer, .flag = "--stale", .desc = "With decision: only open decisions nothing needs whose own and raisers' newest events are all older than this many days." },
    } }};

    const p_out = Param{ .name = "out", .kind = .string, .flag = "--out", .desc = "Output path, relative to the store root." };
    const render_tools = [_]Tool{.{ .name = "render", .params = &.{p_out} }};
    const tree_tools = [_]Tool{.{ .name = "tree", .argv = &.{"--json"}, .params = &.{.{ .name = "id", .kind = .string, .desc = "Arc or task id (any unique prefix). Omit for the whole arc forest: root arcs nested by direct `in`, each arc node with drained/progress/standing/compacted/parents." }} }};
    const compact_tools = [_]Tool{.{ .name = "compact" }};

    const archive_tools = [_]Tool{.{ .name = "archive", .params = &.{
        p_term,
        .{ .name = "arc", .kind = .string, .flag = "--arc", .desc = "Only this arc's done members." },
        .{ .name = "tag", .kind = .string, .flag = "--tag", .desc = "Only done tasks carrying this tag." },
        p_out,
        .{ .name = "landed", .kind = .string, .flag = "--landed", .desc = "The sha every archived task had landed by; heads the run `landed at <sha>`." },
        .{ .name = "dry_run", .kind = .boolean, .flag = "--dry-run", .desc = "Preview without archiving." },
    } }};

    const p_doc_id = Param{ .name = "doc_id", .kind = .string, .required = true, .desc = "The doc id." };
    const doc_tools = [_]Tool{
        .{ .name = "doc_set", .argv = &.{"set"}, .params = &.{
            p_doc_id,
            .{ .name = "path", .kind = .string, .required = true, .desc = "Repo-relative path." },
        } },
        .{ .name = "doc_unset", .argv = &.{"unset"}, .params = &.{p_doc_id} },
        .{ .name = "doc_list", .argv = &.{"list"} },
        .{ .name = "doc_resolve", .argv = &.{"resolve"}, .params = &.{p_doc_id} },
    };

    const show_tools = [_]Tool{.{ .name = "show", .argv = &.{"--json"}, .params = &.{
        .{ .name = "ids", .kind = .string_list, .flag = "--id", .desc = "Task ids resolved independently into a JSON ARRAY, even for one element: each row has `query` and `resolution` (live, compacted, absent, ambiguous+candidates). The call is an error if any is absent or ambiguous (the rows are still returned). Give `id`, `ids`, or both; at least one." },
        .{ .name = "id", .kind = .string, .desc = "One task id (any unique prefix); the result is one bare object (a compacted id is an error result)." },
        .{ .name = "head", .kind = .integer, .flag = "--head", .desc = "Only the first N lines of each body; `body_elided` counts the rest." },
        .{ .name = "tail", .kind = .integer, .flag = "--tail", .desc = "Only the last N lines of each body; `body_elided` counts the rest." },
        .{ .name = "match", .kind = .string, .flag = "--match", .desc = "Only the body paragraphs containing this term (case-insensitive), with line numbers in `body_match`." },
        .{ .name = "context", .kind = .integer, .flag = "--context", .desc = "With `match`: extra lines around each matching paragraph." },
        p_fields_show,
    } }};

    const edit_tools = [_]Tool{.{ .name = "edit", .params = &.{
        p_id,
        .{ .name = "title", .kind = .string, .flag = "--title", .desc = "New title." },
        .{ .name = "body", .kind = .body_edit, .desc = "Body edit; `direction` is required: append keeps the body, replace overwrites it." },
        .{ .name = "add_tag", .kind = .string_list, .flag = "--add-tag", .desc = "Tags to add." },
        .{ .name = "rm_tag", .kind = .string_list, .flag = "--rm-tag", .desc = "Tags to remove." },
        .{ .name = "add_doc", .kind = .string_list, .flag = "--add-doc", .desc = "Doc refs to add." },
        .{ .name = "rm_doc", .kind = .string_list, .flag = "--rm-doc", .desc = "Doc ids whose refs to remove." },
        .{ .name = "priority", .kind = .integer, .flag = "--priority", .desc = "Lower sorts first; 0 = unset." },
    } }};

    const decision_tools = [_]Tool{.{ .name = "decision", .params = &.{
        .{ .name = "question", .kind = .string, .required = true, .desc = "The fork, as a question." },
        .{ .name = "from", .kind = .string, .flag = "--from", .desc = "The task that raised it (provenance; no scheduling effect)." },
        .{ .name = "blocks", .kind = .string_list, .flag = "--blocks", .desc = "Task ids that WAIT for this ruling." },
        .{ .name = "in", .kind = .string, .flag = "--in", .desc = "Add to this already-declared arc." },
        .{ .name = "seq", .kind = .integer, .flag = "--seq", .desc = "Arc sequence (with `in`)." },
        .{ .name = "tag", .kind = .string_list, .flag = "--tag", .desc = "Tags." },
        .{ .name = "body", .kind = .string, .flag = "--body", .desc = "Detail behind the question." },
    } }};

    const rule_tools = [_]Tool{.{ .name = "rule", .params = &.{
        p_id,
        .{ .name = "text", .kind = .string, .desc = "The ruling (required unless stamp). Appended to the decision's body; closes it, releasing whatever it blocked." },
        .{ .name = "by", .kind = .string, .flag = "--by", .desc = "Who ruled: `scott` (the orchestrator entering his answer) or `rec-bot` (needs cites). Omitted = unknown provenance." },
        .{ .name = "stamp", .kind = .boolean, .flag = "--stamp", .desc = "Backfill `by` (required) on an already-ruled decision that has none: writes provenance only, no text, body and state untouched; refuses one that already has a `by`. Also accepts a compacted decision (appends a tombstone-amend)." },
        .{ .name = "cites", .kind = .string_list, .flag = "--cites", .desc = "With by=rec-bot: ruled decision ids and/or doc#section citations the closure rests on." },
    } }};

    const provenance_tools = [_]Tool{.{ .name = "provenance", .argv = &.{"--json"}, .params = &.{
        .{ .name = "id", .kind = .string, .desc = "Trace only this ruling." },
        .{ .name = "known", .kind = .boolean, .flag = "--known", .desc = "Hide rulings whose only failure is an unrecorded `by` anywhere in the chain (legacy leaf); keep only genuinely broken chains." },
    } }};

    const log_tools = [_]Tool{.{ .name = "log", .argv = &.{"--json"}, .params = &.{
        .{ .name = "id", .kind = .string, .desc = "Only this task's events." },
        p_limit,
        .{ .name = "since", .kind = .string, .flag = "--since", .desc = "Only events at or after this time: epoch ms or UTC YYYY-MM-DD[THH:MM:SS[Z]]." },
        .{ .name = "op", .kind = .string_list, .flag = "--op", .desc = "Only these wire op names (setState, add, ...)." },
    } }};

    const stale_tools = [_]Tool{.{ .name = "stale", .argv = &.{"--json"} }};

    const version_tools = [_]Tool{.{ .name = "version", .argv = &.{"--json"} }};

    const lint_tools = [_]Tool{.{ .name = "lint", .argv = &.{"--json"} }};

    // READ-ONLY over MCP, deliberately: neither `--rebuild` nor `--verify` is
    // exposed. `--rebuild` is a one-shot migration that shells out to `git log
    // --all -p` (~31s, ~162MB on a real repo) and writes the index — an
    // orchestrator runs it once from the CLI; exposing it here would also make
    // `readOnlyHint` a lie, since that hint is derived from `argv` alone and
    // could not see a `rebuild: true` argument coming. `--verify` IS read-only
    // (never writes), but shares `--rebuild`'s full-history-walk cost — an MCP
    // caller has no reason to expect an ~80s tool call, so it stays a CLI-only,
    // orchestrator-invoked check for the same reason `--rebuild` is.
    const tombstones_tools = [_]Tool{.{ .name = "tombstones", .argv = &.{"--json"} }};

    /// Print one verb's help (from `verbs`), or fall back to the full usage
    /// overview for an unknown/absent verb (so `trk help nonsense` still helps).
    fn helpFor(self: *Cli, cmd: []const u8) !void {
        for (verbs) |v| {
            if (std.mem.eql(u8, v.name, cmd)) {
                try self.write(v.text);
                try self.write("\n");
                return;
            }
        }
        return self.usage();
    }

    fn usage(self: *Cli) !void {
        try self.write(
            \\trk — an in-repo issue tracker
            \\
            \\Usage:
            \\  trk [--tree main|<path>] <verb> ...   global, before the verb: operate on that checkout's
            \\      store instead of the one found by walking up from cwd. `main` is the main checkout of
            \\      the repository containing cwd (works from a linked worktree); <path> must be the main
            \\      checkout or one of its linked worktrees; a relative <path> is relative to the cwd. Same
            \\      resolver as the MCP server's `tree`. Needs a git repository.
            \\      The store is opened at exactly that root (no walk-up); TRK_READONLY still applies.
            \\  trk init [--out <path>] [--force] [--no-gitattributes] [--no-gitignore]   scaffold
            \\      .tracker/ + config.json + .tracker/.gitattributes + .tracker/.gitignore + a starter
            \\      TODO.md. Idempotent and non-destructive: never overwrites an existing TODO.md,
            \\      .gitattributes, or .gitignore (or config.json without --force).
            \\      --out sets config's render.out (default docs/TODO.md).
            \\  trk add "<title>" [--body <s>] [--tag <t> ...] [--doc <doc_id[#section]> ...] [--in <arc> [--seq <n>]] [--arc]
            \\                    [--needs <id> ...] [--priority <n>] [-v]   (prints the new ULID; -v = friendly)
            \\      Neither --in nor --arc -> warns to stderr (escalate via config's add.arcless).
            \\  trk dep <needer> --needs <prereq> [--needs <prereq> ...]
            \\      mark <needer> as needing prerequisite <prereq>. ONE positional, prereqs
            \\      flagged — two bare positionals could be swapped, and the swap wired a
            \\      valid edge backwards with no error. `trk dep A B` is now a usage error.
            \\  trk undep <needer> --needs <prereq> [--needs <prereq> ...]
            \\      remove the edge (tombstone; no-op if absent). Same shape as `dep`.
            \\  trk in <task> <arc> [--seq <n>]   add task to an arc, task FIRST (NOT the same order as
            \\      `dep`'s arc-needs-task phrasing — see `trk in --help`)
            \\  trk unin <task> <arc>         remove the <task> in <arc> edge (tombstone; no-op if absent;
            \\      same arg order as `trk in` — fixes a swapped-argument `in` mistake)
            \\  trk arc <id> [--undo] [--standing [--undo]]   declare/retract <id> as an arc root
            \\      --standing marks a perpetual-category arc (never surfaces in `next`,
            \\      drained or not, but still accepts new members); `--standing --undo`
            \\      clears just the mark.
            \\  trk migrate-arcs             backfill real declarations for legacy `arc:` tags AND in-edge-only arcs; idempotent
            \\  trk migrate-shorts [--min <n>]   freeze every task's CURRENT short id so it never changes again
            \\      --min <n> is a one-time REPAIR: also lengthens an already-frozen short below n
            \\  trk state <id> <open|claimed|submitted|done|blocked|dropped> [--holder <who>]
            \\      `claimed` = the lease ("this task is taken"; hides it from `next`; needs --holder).
            \\      `submitted` = a builder's self-report ("this commit completes it, pending
            \\      verification") — safe for a compile-only agent, unlike `done`.
            \\  trk release <id> [--holder <who>] | --holder <who>   release a lease (claimed -> open)
            \\  trk next [--arc <id>] [--not-tag <t> ...] [--limit <n>] [--json] [<term> ...]   the ready frontier
            \\  trk list [--arc <id> | --no-arc] [--state <s>] [--tag <t>] [--not-tag <t> ...] [--limit <n>] [--json] [<term> ...]
            \\      <term> (bare or --word <term>, repeatable) ANDs a case-insensitive
            \\      substring search over title+body+tags. --not-tag (repeatable, ANDed
            \\      exclusion) drops any task carrying that tag. --no-arc lists every task in
            \\      no arc. --json emits a machine-readable array
            \\      (id/short/title/body/state/priority/seq?/tags).
            \\  trk render [--out <path>]    the TODO.md markdown projection (--out > config render.out > stdout)
            \\      Header reports an arc-less drift count every regeneration.
            \\  trk tree <arc-or-task>       the ASCII prereq hierarchy
            \\  trk archive [<term> ...] [--arc <id>] [--tag <t>] [--out <path>] [--landed <sha>] [--dry-run]
            \\      Graduate DONE tasks to the changelog: emit them as markdown bullets
            \\      (appended to --out/config target under a dated heading, else stdout),
            \\      then flip each to `archived` so it leaves every view (structural
            \\      dedup). --landed names the sha in the heading. --dry-run previews on
            \\      stdout without archiving.
            \\  trk config set <key> <json> | unset <key>   change one .tracker/config.json key
            \\  trk compact [--dry-run]      rewrite snapshot + truncate log (drops archived/dropped)
            \\  trk doc set <doc_id> <path>  register/update a doc_id -> repo-relative path
            \\  trk doc unset <doc_id>       remove a doc_id registration
            \\  trk doc list                 print all registered doc_id -> path mappings
            \\  trk doc resolve <doc_id>     print the path for a doc_id
            \\  trk show <id> [--body | --json]   full task detail
            \\  trk edit <id> [--title <s>] [--replace-body <s|->] [--append-body <s|->]
            \\                [--add-tag <t> ...] [--rm-tag <t> ...]
            \\                [--add-doc <doc_id[#section]> ...] [--rm-doc <doc_id> ...] [--priority <n>]
            \\      A body edit must NAME its direction; there is no `--body` (hard error).
            \\      --append-body reads the current body through trk's own log+snapshot fold,
            \\      which an external read-modify-write cannot do correctly.
            \\  trk decision "<question>" [--from <id>] [--blocks <id> ...]
            \\      Raise a fork as its own node, at the moment you write it. Excluded from
            \\      `next` (a question is not buildable work); --blocks wires the tasks that
            \\      WAIT for the ruling. `trk list --decision --state open` is the sweep.
            \\  trk rule <id> <ruling text|->   record the answer and CLOSE the decision,
            \\      atomically — which releases everything --blocks held back, with no second
            \\      command. Refuses on anything that is not a declared decision.
            \\  trk migrate-decisions --from-tag <tag> [--dry-run]
            \\      One-shot move off a legacy tag-plus-prose convention (see its --help).
            \\  trk log [<id>] [--limit <n>] event history (most-recent-last)
            \\  trk version [--json]         build commit + verb/flag list (also `trk --version`)
            \\  trk stale                    open or claimed tasks cited in a landed commit but never closed
            \\  trk stale-rulings [--json]   open work that raises a now-RULED decision but never touched its body since
            \\  trk provenance [<id>] [--known] [--json]   rulings with no citation path back to Scott
            \\  trk lint [--json]            store lint (priority inversions)
            \\  trk lost-appends [--json]    body text a later whole-body write silently discarded
            \\  trk tombstones [--rebuild | --verify] [--json]   the index of tasks `compact` GC'd
            \\  trk mcp-serve                serve the verbs as MCP tools over stdio (see `trk mcp-serve --help`)
            \\
            \\Ids accept any unique prefix (git-short-hash style). A task minted after
            \\short-id freezing (or migrated via `trk migrate-shorts`) always displays
            \\the SAME short id — it never changes on add/archive/compact. A task with
            \\no frozen short falls back to a dynamically-computed prefix that can
            \\change as the id set changes; `trk migrate-shorts` freezes it in place.
            \\Per-verb help: `trk <verb> --help`  (or  `trk help <verb>`).
            \\
            \\.tracker/ is found by walking up from cwd (git-style), bounded at a linked
            \\worktree's root (never escapes into an enclosing repo's tracker).
            \\TRK_READONLY=1 in the environment refuses every mutating verb.
            \\
        );
    }

    // ----------------------------------------------------------- id resolution

    /// Resolve a (possibly short) id string to a full task id. Accepts:
    ///   - a full 26-char ULID (parsed/canonicalized), OR
    ///   - a unique case-insensitive prefix of an existing task's id.
    /// Errors cleanly (with candidate list) on ambiguity / no-match / bad chars.
    pub fn resolve(self: *Cli, s: []const u8) Error!Ulid {
        // Full ULID: parse + verify it exists (a full id that isn't a task is a
        // NoSuchId, not a parse success that later faults).
        if (s.len == ulid.len) {
            const u = ulid.parse(s) catch {
                try self.print("trk: '{s}' is not a valid id\n", .{s});
                return error.BadId;
            };
            if (self.store.get(u) == null) {
                try self.print("trk: no task with id {s}\n", .{s});
                return error.NoSuchId;
            }
            return u;
        }
        if (s.len == 0) {
            try self.write("trk: empty id\n");
            return error.BadId;
        }
        // A `-`-leading token in an id slot is a misspelled FLAG that the
        // parser swallowed as the positional, not an id anyone meant to type —
        // no ULID or short id begins with a dash. Same misdirection `cmdAdd`
        // carried (01M1FMMFZ): `trk edit --titel x` used to answer "no task
        // matches prefix '--titel'", sending the reader to look for a task.
        // Routing it through `unknownFlag` names the near-miss instead.
        if (s[0] == '-') return self.unknownFlag(s);

        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);

        // Exact tier first (01M2Y2JV5): a FROZEN short is a task's stable
        // printed name, so it must resolve to that task even when later mints
        // took longer shorts extending it — under the prefix rule alone the
        // input really is ambiguous, which is why this is a tier ahead of the
        // prefix matcher rather than a tweak to it. Only when the exact tier
        // is empty does prefix extension get a say. Two tasks CAN freeze the
        // same short (parallel worktrees minting in one millisecond); that
        // stays ambiguous, listed by the prefix path below.
        {
            var exact: ?Ulid = null;
            var n_exact: usize = 0;
            for (ids) |id| {
                const sh = (self.store.get(id) orelse continue).short orelse continue;
                if (std.ascii.eqlIgnoreCase(s, sh)) {
                    n_exact += 1;
                    exact = id;
                }
            }
            if (n_exact == 1) return exact.?;
            // No live task owns this short, but a COMPACTED one did: its
            // printed name must not resolve to whatever live task happens to
            // extend it, nor read as ambiguous among them. NoSuchId hands
            // `show`/`tree` to their tombstone path, where the same exact tier
            // (`Store.lookupTombstone`) names it.
            if (n_exact == 0 and self.store.exactTombstone(s) != null) {
                try self.print("trk: '{s}' names a compacted task, not a live one (`trk show {s}`)\n", .{ s, s });
                return error.NoSuchId;
            }
        }

        // Prefix match (case-insensitive, against the canonical upper-case text).

        var match: ?Ulid = null;
        var n_matches: usize = 0;
        for (ids) |id| {
            if (Store.citationMatches(s, &id.text)) {
                n_matches += 1;
                if (match == null) match = id;
            }
        }
        if (n_matches == 0) {
            try self.print("trk: no task matches prefix '{s}'\n", .{s});
            return error.NoSuchId;
        }
        if (n_matches > 1) {
            try self.print("trk: prefix '{s}' is ambiguous ({d} matches):\n", .{ s, n_matches });
            for (ids) |id| {
                if (Store.citationMatches(s, &id.text)) {
                    const t = self.store.get(id).?;
                    var sb: [ulid.len]u8 = undefined;
                    try self.print("  {s}  {s}\n", .{ try self.shortId(id, &sb), t.title });
                }
            }
            return error.AmbiguousId;
        }
        return match.?;
    }

    /// A live miss whose prefix names `n` compacted tasks: rewind the "no task
    /// matches" line `resolve` printed (back to `mark`), say so, optionally list
    /// the candidates, and return `AmbiguousId`.
    fn ambiguousCompacted(self: *Cli, mark: usize, want: []const u8, n: usize, list: bool) Error {
        self.out.shrinkRetainingCapacity(mark);
        try self.print("trk: prefix '{s}' matches no live task and {d} compacted ones{s}\n", .{ want, n, if (list) ":" else "" });
        if (list) for (self.store.tombstones.items) |*tb| {
            if (!tombstoneCited(want, tb)) continue;
            try self.print("  {s}  {s}\n", .{ tb.short orelse &tb.id.text, tb.title });
        };
        return error.AmbiguousId;
    }

    const Resolved = union(enum) { live: Ulid, compacted: *const tracker.store.Tombstone };

    /// `resolve`, but a live miss that names exactly one COMPACTED task yields
    /// its tombstone (the live store always wins). The "no task matches" line
    /// `resolve` printed is rewound first, as `show` does. A miss that matches
    /// no tombstone either keeps `resolve`'s answer.
    fn resolveOrCompacted(self: *Cli, s: []const u8) Error!Resolved {
        const mark = self.out.items.len;
        const id = self.resolve(s) catch |e| {
            if (e != error.NoSuchId) return e;
            switch (self.store.lookupTombstone(s)) {
                .none => return e,
                .ambiguous => |n| return self.ambiguousCompacted(mark, s, n, false),
                .one => |tb| {
                    self.out.shrinkRetainingCapacity(mark);
                    return .{ .compacted = tb };
                },
            }
        };
        return .{ .live = id };
    }

    /// Shared prefix-search: the shortest prefix of `id.text` (>= `floor`,
    /// capped at the full ULID) that collides with no entry in `ids` other than
    /// `id` itself. `Subject` says whether `id` is a member of `ids`:
    ///   - `.display_self` (a live id): its own entry matches, so one match is
    ///     tolerated.
    ///   - `.foreign` (not in `ids`: a mint-time id, or a compacted/unknown id
    ///     being printed): any match is a real collision to extend past.
    /// Written into the caller-provided `buf`; returns a slice of `buf`. No heap
    /// allocation. Lookup is O(N·len) over the id set — fine for an in-repo backlog.
    const Subject = enum { display_self, foreign };

    fn shortestPrefix(id: Ulid, ids: []const Ulid, floor: usize, subject: Subject, buf: *[ulid.len]u8) []const u8 {
        const max_collisions: usize = switch (subject) {
            .display_self => 1,
            .foreign => 0,
        };
        var n: usize = @min(floor, ulid.len);
        while (n < ulid.len) : (n += 1) {
            var collisions: usize = 0;
            for (ids) |other| {
                if (std.mem.eql(u8, id.text[0..n], other.text[0..n])) collisions += 1;
            }
            if (collisions <= max_collisions) break;
        }
        @memcpy(buf[0..n], id.text[0..n]);
        return buf[0..n];
    }

    /// The short id to DISPLAY for `id`. If a short was frozen for this task
    /// (at mint time via `mintShortId`, or later via `trk migrate-shorts`),
    /// returns it verbatim — stable forever, independent of the live id set.
    /// Otherwise falls back to the legacy dynamically-computed prefix (>=
    /// `min_short`), which is UNSTABLE: it moves as the id set moves (an add,
    /// an archive, a compact can all change it). Written into the
    /// caller-provided `buf`; returns a slice of `buf`. No heap allocation
    /// needed by the caller (two short ids in one line want two buffers).
    pub fn shortId(self: *Cli, id: Ulid, buf: *[ulid.len]u8) ![]const u8 {
        if (self.store.get(id)) |t| {
            if (t.short) |s| if (s.len <= buf.len) {
                @memcpy(buf[0..s.len], s);
                return buf[0..s.len];
            };
        } else if (self.store.tombstoneFor(id)) |tb| {
            // A compacted id prints as the short it froze (provenance chains).
            if (tb.short) |s| if (s.len <= buf.len) {
                @memcpy(buf[0..s.len], s);
                return buf[0..s.len];
            };
        }
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);
        const subject: Subject = if (self.store.get(id) != null) .display_self else .foreign;
        return shortestPrefix(id, ids, min_short, subject, buf);
    }

    /// The short id to FREEZE for a newly-minted `id` that is NOT YET in the
    /// store (called before `store.append(.add)`). The shortest prefix (>=
    /// `min_short_mint`) that does not collide with any EXISTING task's id —
    /// collision handling is one-sided: only the new id's candidate is ever
    /// extended; an already-frozen short is never touched. The caller embeds
    /// the result in the `add` event's `short` field so it persists forever.
    pub fn mintShortId(self: *Cli, id: Ulid, buf: *[ulid.len]u8) ![]const u8 {
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);
        return shortestPrefix(id, ids, min_short_mint, .foreign, buf);
    }

    // ----------------------------------------------------------- small parse helpers

    fn parseI32(self: *Cli, s: []const u8) Error!i32 {
        return std.fmt.parseInt(i32, s, 10) catch {
            try self.print("trk: '{s}' is not a number\n", .{s});
            return error.BadNumber;
        };
    }

    fn parseUsize(self: *Cli, s: []const u8) Error!usize {
        return std.fmt.parseInt(usize, s, 10) catch {
            try self.print("trk: '{s}' is not a non-negative number\n", .{s});
            return error.BadNumber;
        };
    }

    /// Report an argument the parser could not use, and return the error to
    /// propagate. Every `unknown flag` site goes through here.
    ///
    /// What it exists to fix (01M1FMMFZ): the message used to be a bare
    /// `unknown flag '<arg>'`, and on a positional-title verb the `<arg>` it
    /// named was the wrong one. `trk add --tags=a,b "<title>"` swallowed
    /// `--tags=a,b` into the title slot, met the real title as an unexpected
    /// second positional, and blamed THAT — pointing at the one argument in the
    /// line that was correct. The cost is not cosmetic: it sends you to inspect
    /// a long, backtick-and-em-dash-bearing title written through a heredoc,
    /// hunting a quoting bug that was never there. `cmdAdd` now takes the first
    /// BARE token as the title so the blame lands on the token that actually
    /// failed to parse; this function makes the message worth reading when it
    /// gets there.
    ///
    /// Three shapes, because three different mistakes reach here:
    ///   * `--tag=x` — an `=`-joined value. No verb flag takes one (only the global
    ///     `--tree=<path>`, consumed before dispatch), and
    ///     that is exactly why it is worth saying out loud rather than just
    ///     "unknown flag": the spelling is plausible, and the fix is a space.
    ///   * `--tags` — a near-miss on a real flag. The whole class of error is
    ///     someone reaching for the plural of a REPEATABLE option (`--tag <t>
    ///     ...`), which is a one-character edit, so a bounded edit distance over
    ///     the verb's own vocabulary names the right spelling nearly every time.
    ///   * a bare token — not a flag at all, just one positional too many.
    /// Returns the ERROR VALUE rather than an error union, so every call site
    /// — including `parseNeedsArgs`, which returns a struct — is the same one
    /// line: `return self.unknownFlag(arg);`.
    fn unknownFlag(self: *Cli, arg: []const u8) Error {
        self.reportUnknownFlag(arg) catch |e| return e;
        return error.UnknownFlag;
    }

    /// The id slots a verb's usage line opens with (`<task> <arc>` for `in`),
    /// read off the first line of its help text so the flag-before-positional
    /// diagnosis names every slot, not just the first. `<id>` when the usage
    /// line opens with anything else.
    fn leadingPositionals(v: Verb) []const u8 {
        const nl = std.mem.findScalar(u8, v.text, '\n') orelse v.text.len;
        const line = v.text[0..nl];
        const head = std.mem.find(u8, line, v.name) orelse return "<id>";
        const start = head + v.name.len;
        var rest = std.mem.trimStart(u8, line[start..], " ");
        const rest_start = line.len - rest.len;
        var end = rest_start;
        while (rest.len > 0 and rest[0] == '<') {
            const sp = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
            end = rest_start + (line.len - rest_start - rest.len) + sp;
            rest = std.mem.trimStart(u8, rest[sp..], " ");
        }
        if (end == rest_start) return "<id>";
        return line[rest_start..end];
    }

    fn reportUnknownFlag(self: *Cli, arg: []const u8) Error!void {
        const verb = if (self.current_verb) |v| v.name else "";
        const known: []const []const u8 = if (self.current_verb) |v| v.flags else &.{};

        if (arg.len == 0 or arg[0] != '-') {
            try self.print("trk: unexpected argument '{s}' — it is not a flag, and this verb has no", .{arg});
            if (verb.len > 0) {
                try self.print(" further positional to put it in (trk {s} --help)\n", .{verb});
            } else {
                try self.write(" further positional to put it in\n");
            }
            return;
        }

        // `--flag=value`: report the JOINED form, but search on the flag half —
        // `--tags=a,b` is both mistakes at once and the near-miss is the more
        // useful half to name.
        const eq = std.mem.findScalar(u8, arg, '=');
        const name = if (eq) |e| arg[0..e] else arg;
        if (eq != null and isKnownFlag(known, name)) {
            try self.print(
                "trk: '{s}' — trk flags never take an =-joined value; pass it as the next argument: {s} {s}\n",
                .{ arg, name, arg[eq.? + 1 ..] },
            );
            return;
        }

        // A VALID flag landing here is one the id slot swallowed (`trk arc
        // --standing X`): resolve() hands over the first token as the
        // positional. "Did you mean '--standing'?" would answer the flag with
        // itself; the real fault is the order.
        if (eq == null and isKnownFlag(known, name)) {
            const slots = if (self.current_verb) |v| leadingPositionals(v.*) else "<id>";
            try self.print("trk: '{s}' is a flag of this verb; the {s} comes first: trk {s} {s} {s}\n", .{ name, slots, verb, slots, name });
            return;
        }

        if (std.mem.eql(u8, name, "--tree")) {
            try self.print("trk: unknown flag '--tree' — it is a global flag and must come BEFORE the verb: trk --tree <main|path> {s} ...\n", .{verb});
            return;
        }
        try self.print("trk: unknown flag '{s}'", .{arg});
        if (nearestFlag(known, name)) |near| {
            try self.print(" — did you mean '{s}'?", .{near});
        }
        if (verb.len > 0) try self.print(" (trk {s} --help lists the flags it takes)", .{verb});
        try self.write("\n");
    }

    fn isKnownFlag(known: []const []const u8, name: []const u8) bool {
        for (known) |k| if (std.mem.eql(u8, k, name)) return true;
        return false;
    }

    /// The closest flag in `known` to `name` within an edit distance of 2, or
    /// null. Two, not one: it catches `--tags`/`--tag` (the plural, the case
    /// this was built for) and `--priorty`/`--priority` alike, while still
    /// being far too tight to suggest `--tag` for `--json`. Compared on the
    /// full spelling INCLUDING the dashes, so `-tag` (one dash) is a distance-1
    /// hit on `--tag` rather than a distance-0 tie with everything.
    fn nearestFlag(known: []const []const u8, name: []const u8) ?[]const u8 {
        var best: ?[]const u8 = null;
        var best_d: usize = 3;
        for (known) |k| {
            const d = editDistance(name, k) orelse continue;
            if (d < best_d) {
                best_d = d;
                best = k;
            }
        }
        return best;
    }

    /// Levenshtein distance, or null if either side is longer than the row
    /// buffer (no trk flag comes close; a pasted-garbage "flag" can, and a
    /// suggestion is worthless there anyway).
    fn editDistance(a: []const u8, b: []const u8) ?usize {
        var prev: [64]usize = undefined;
        var cur: [64]usize = undefined;
        if (a.len + 1 > prev.len or b.len + 1 > prev.len) return null;
        for (0..b.len + 1) |j| prev[j] = j;
        for (a, 0..) |ca, i| {
            cur[0] = i + 1;
            for (b, 0..) |cb, j| {
                const sub = prev[j] + @intFromBool(ca != cb);
                const del = prev[j + 1] + 1;
                const ins = cur[j] + 1;
                cur[j + 1] = @min(sub, @min(del, ins));
            }
            @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
        }
        return prev[b.len];
    }

    /// A tag value: `flagVal`, but never empty (an empty tag would collide with
    /// `--count-by tag`'s no-value key and names nothing).
    fn tagVal(self: *Cli, args: []const []const u8, i: *usize, flag: []const u8) Error![]const u8 {
        const v = try self.flagVal(args, i, flag);
        if (v.len == 0) {
            try self.print("trk: {s} needs a non-empty tag\n", .{flag});
            return error.UsageError;
        }
        try self.refuseLineBreak(flag, "tag", v);
        return v;
    }

    /// Read the next arg as a flag value or report a clean missing-arg error.
    fn flagVal(self: *Cli, args: []const []const u8, i: *usize, flag: []const u8) Error![]const u8 {
        if (i.* + 1 >= args.len) {
            try self.print("trk: {s} needs a value\n", .{flag});
            return error.MissingArgument;
        }
        i.* += 1;
        return args[i.*];
    }

    /// True iff `path` (relative to `self.dir`) exists.
    fn fileExists(self: *Cli, path: []const u8) bool {
        return self.dirHas(self.dir, path);
    }

    /// Best-effort `mkdir -p` of `path`'s parent under `self.dir`; a failure
    /// is left for the write that follows to surface.
    fn ensureParentDir(self: *Cli, path: []const u8) void {
        const d = std.Io.Dir.path.dirname(path) orelse return;
        if (d.len == 0) return;
        if (self.dir.createDirPathOpen(self.io, d, .{})) |pd| {
            var pdv = pd;
            pdv.close(self.io);
        } else |_| {}
    }

    /// Write `data` to `path` under `self.dir`, best-effort creating the parent
    /// directory chain first (`writeFile` alone does no `mkdir -p`, so a config
    /// render.out like `docs/TODO.md` in a fresh checkout would else fail). The
    /// mkdir is best-effort — if it fails, the `writeFile` surfaces the real error.
    fn writeOutFile(self: *Cli, path: []const u8, data: []const u8) Error!void {
        self.ensureParentDir(path);
        try self.dir.writeFile(self.io, .{ .sub_path = path, .data = data, .flags = .{} });
    }

    /// Append `data` at the end of `path` under `self.dir` (created if absent,
    /// parent chain best-effort like `writeOutFile`), preceded by a blank-line
    /// separator when the file already has content. For accumulating targets
    /// (the changelog): `render` regenerates its whole projection so it
    /// truncates; `archive` emits increments, so truncating would destroy the
    /// prior records.
    fn appendOutFile(self: *Cli, path: []const u8, data: []const u8) Error!void {
        self.ensureParentDir(path);
        var f = try self.dir.createFile(self.io, path, .{ .read = true, .truncate = false });
        defer f.close(self.io);
        var end = try f.length(self.io);
        if (end > 0) {
            try f.writePositionalAll(self.io, "\n", end);
            end += 1;
        }
        try f.writePositionalAll(self.io, data, end);
    }

    // ----------------------------------------------------------- init

    /// `trk init [--out <path>] [--force] [--no-gitattributes] [--no-gitignore]`
    /// — scaffold a fresh project's tracker.
    /// Artifacts, each created only if absent (idempotent, non-destructive):
    ///   1. `.tracker/` + an empty `log.jsonl` (today made lazily on first write;
    ///      init makes it explicit so `trk next` works immediately),
    ///   2. `.tracker/config.json` with a default `render.out` (rewritten only
    ///      under `--force`),
    ///   3. `.tracker/.gitattributes` — the merge semantics the whole model rests
    ///      on (see `store.gitattributes_text`), skippable with
    ///      `--no-gitattributes` for a repo that manages attributes centrally,
    ///   4. `.tracker/.gitignore` — ignores `compact`'s pre-rewrite `backup/`
    ///      runs (see `store.gitignore_text`) so they never become a permanent
    ///      untracked stray in `git status`, skippable with `--no-gitignore`
    ///      for a repo that manages ignores centrally,
    ///   5. a starter `TODO.md` at the render path — a valid empty projection.
    /// The TODO.md is NEVER overwritten (unlike `trk render`, which regenerates
    /// its projection by design): if one exists init leaves it and reports it, so
    /// init can't clobber a live projection or a user's file.
    fn cmdInit(self: *Cli, args: []const []const u8) Error!void {
        var out_arg: ?[]const u8 = null;
        var force = false;
        var write_attrs = true;
        var write_ignore = true;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--out")) {
                out_arg = try self.flagVal(args, &i, "--out");
            } else if (std.mem.eql(u8, args[i], "--force")) {
                force = true;
            } else if (std.mem.eql(u8, args[i], "--no-gitattributes")) {
                write_attrs = false;
            } else if (std.mem.eql(u8, args[i], "--no-gitignore")) {
                write_ignore = false;
            } else {
                return self.unknownFlag(args[i]);
            }
        }

        const sd = tracker.store.tracker_subdir;
        const default_out = "docs/TODO.md";

        // 1. .tracker/ + an empty log.jsonl (createDirPathOpen is mkdir -p; idempotent).
        var sub = self.dir.createDirPathOpen(self.io, sd, .{}) catch {
            try self.print("trk: init: cannot create {s}/\n", .{sd});
            return error.WriteFailed;
        };
        defer sub.close(self.io);
        const log_existed = blk: {
            sub.access(self.io, tracker.store.log_name, .{}) catch break :blk false;
            break :blk true;
        };
        if (!log_existed) {
            var lf = sub.createFile(self.io, tracker.store.log_name, .{ .truncate = false }) catch {
                try self.print("trk: init: cannot create {s}/{s}\n", .{ sd, tracker.store.log_name });
                return error.WriteFailed;
            };
            lf.close(self.io);
            try self.print("created {s}/{s}\n", .{ sd, tracker.store.log_name });
        } else {
            try self.print("{s}/{s} already exists\n", .{ sd, tracker.store.log_name });
        }

        // 2. config.json — write if absent (or --force). An existing config's
        //    render.out wins over --out for the seed step below (don't fight a
        //    path the project already chose).
        const cfg = tracker.store.config_name;
        const cfg_existed = self.dirHas(sub, cfg);
        var render_out: []const u8 = out_arg orelse default_out;
        if (cfg_existed and !force) {
            if (self.store.config.render_out) |ro| render_out = ro;
            try self.print("{s}/{s} already exists (use --force to rewrite)\n", .{ sd, cfg });
        } else {
            var cbuf: std.ArrayList(u8) = .empty;
            defer cbuf.deinit(self.gpa);
            // The path is JSON-ESCAPED (a Windows `docs\TODO.md` or a quote would
            // otherwise corrupt the file), and written atomically: `--force`
            // replaces a config a reader may be loading.
            try cbuf.appendSlice(self.gpa, "{\n  \"render\": { \"out\": ");
            try codec.writeJsonString(&cbuf, self.gpa, render_out);
            try cbuf.appendSlice(self.gpa, " },\n  \"archive\": { \"out\": null }\n}\n");
            self.store.atomicWrite(sub, cfg, cbuf.items) catch {
                try self.print("trk: init: cannot write {s}/{s}\n", .{ sd, cfg });
                return error.WriteFailed;
            };
            try self.print("{s} {s}/{s} (render.out = {s})\n", .{
                if (cfg_existed) "rewrote" else "created",
                sd,
                cfg,
                render_out,
            });
        }

        // 3. .tracker/.gitattributes — never overwritten (a project may have
        //    tuned it), and never written at the repo ROOT: git resolves
        //    attributes per directory and the nearest file wins, so keeping the
        //    pins here makes them immune to a later root-level `*.jsonl` glob
        //    instead of dependent on a "keep these lines last" convention.
        if (write_attrs) {
            const ga = tracker.store.gitattributes_name;
            if (self.dirHas(sub, ga)) {
                try self.print("{s}/{s} already exists — left untouched\n", .{ sd, ga });
            } else {
                sub.writeFile(self.io, .{
                    .sub_path = ga,
                    .data = tracker.store.gitattributes_text,
                    .flags = .{},
                }) catch {
                    try self.print("trk: init: cannot write {s}/{s}\n", .{ sd, ga });
                    return error.WriteFailed;
                };
                try self.print("created {s}/{s} (log union-merges; the baselines conflict on purpose)\n", .{ sd, ga });
            }
        }

        // 4. .tracker/.gitignore — never overwritten, and never written at the
        //    repo ROOT for the same reason .gitattributes isn't: git resolves
        //    ignores per directory, so a pattern here can't be missed by a repo
        //    whose root .gitignore never learned about compact's backup dir.
        if (write_ignore) {
            const gi = tracker.store.gitignore_name;
            if (self.dirHas(sub, gi)) {
                try self.print("{s}/{s} already exists — left untouched\n", .{ sd, gi });
            } else {
                sub.writeFile(self.io, .{
                    .sub_path = gi,
                    .data = tracker.store.gitignore_text,
                    .flags = .{},
                }) catch {
                    try self.print("trk: init: cannot write {s}/{s}\n", .{ sd, gi });
                    return error.WriteFailed;
                };
                try self.print("created {s}/{s} (ignores compact's backup/ runs)\n", .{ sd, gi });
            }
        }

        // 5. Seed a starter TODO.md at render_out — ONLY if none exists.
        if (self.fileExists(render_out)) {
            try self.print("{s} already exists — left untouched (init never overwrites it)\n", .{render_out});
        } else {
            var md: std.ArrayList(u8) = .empty;
            defer md.deinit(self.gpa);
            try self.renderMarkdown(&md, self.store.config.render_brief);
            try self.writeOutFile(render_out, md.items);
            try self.print("seeded {s} (starter projection)\n", .{render_out});
        }
    }

    /// True iff `name` exists directly inside the already-open dir `d`.
    fn dirHas(self: *Cli, d: Io.Dir, name: []const u8) bool {
        d.access(self.io, name, .{}) catch return false;
        return true;
    }

    // ----------------------------------------------------------- add

    fn isBlank(s: []const u8) bool {
        return std.mem.trim(u8, s, " \t\r\n").len == 0;
    }

    /// Refuse a title or tag holding a CR or LF: both render onto ONE markdown
    /// line (bullet, heading, `#tag`), so a break would end it early and start
    /// a block of the writer's choosing in TODO.md. `what` names the value.
    fn refuseLineBreak(self: *Cli, verb: []const u8, what: []const u8, v: []const u8) Error!void {
        if (std.mem.findAny(u8, v, "\r\n") == null) return;
        try self.print("trk: {s}: the {s} may not contain a newline — it is rendered on one line\n", .{ verb, what });
        return error.UsageError;
    }

    fn cmdAdd(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) {
            try self.write("trk: add needs a \"<title>\"\n");
            return error.MissingArgument;
        }
        // The title is the first BARE token, not `args[0]` (01M1FMMFZ). Taking
        // args[0] unconditionally meant a misspelled leading flag was swallowed
        // as the title, and the REAL title then arrived as an unexpected second
        // positional and got blamed for it — `trk add --tags=a,b "<title>"`
        // printed `unknown flag '<title>'`, naming the one argument that was
        // correct. Scanning for the first bare token puts the blame on the token
        // that actually failed to parse, and makes `trk add --tag ui "<title>"`
        // (flags first) work as anyone would expect it to.
        var title: ?[]const u8 = null;
        var body: []const u8 = "";
        var body_seen = false;
        // Set when `--body -` read stdin into a fresh allocation (see bodyArg).
        var body_owned = false;
        defer if (body_owned) self.gpa.free(body);
        var priority: ?i32 = null;
        var in_arc: ?[]const u8 = null;
        var declare_arc = false;
        var seq: i32 = 0;
        var seq_given = false;
        var verbose = false;
        var tags: std.ArrayList([]const u8) = .empty;
        defer tags.deinit(self.gpa);
        var needs: std.ArrayList([]const u8) = .empty;
        defer needs.deinit(self.gpa);
        var docs: std.ArrayList([]const u8) = .empty;
        defer docs.deinit(self.gpa);

        // No MCP escape hatch is needed for the scan below, and none exists:
        // `mcp.zig`'s `buildArgv` already refuses a positional value beginning
        // with `-` at the boundary ("the value would be parsed as a flag"), so
        // a title arriving as a typed parameter is non-dash by construction and
        // the first bare token is always it.
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (arg.len == 0 or arg[0] != '-') {
                if (title != null) {
                    try self.print(
                        "trk: add takes exactly one positional (the title) — '{s}' is a second one. " ++
                            "Quote the whole title as ONE argument, and pass everything else as a flag " ++
                            "(trk add --help)\n",
                        .{arg},
                    );
                    return error.UsageError;
                }
                title = arg;
            } else if (std.mem.eql(u8, arg, "--body")) {
                // Refused BEFORE reading: a second `--body -` would overwrite
                // the first stdin buffer and leak it.
                if (body_seen) {
                    try self.write("trk: add: --body given twice — pass the body once\n");
                    return error.UsageError;
                }
                body_seen = true;
                const b = try self.bodyArg("--body", try self.flagVal(args, &i, "--body"));
                body = b.text;
                body_owned = b.owned;
            } else if (std.mem.eql(u8, arg, "--tag")) {
                try tags.append(self.gpa, try self.tagVal(args, &i, "--tag"));
            } else if (std.mem.eql(u8, arg, "--needs")) {
                try needs.append(self.gpa, try self.flagVal(args, &i, "--needs"));
            } else if (std.mem.eql(u8, arg, "--doc")) {
                try docs.append(self.gpa, try self.flagVal(args, &i, "--doc"));
            } else if (std.mem.eql(u8, arg, "--in")) {
                in_arc = try self.flagVal(args, &i, "--in");
            } else if (std.mem.eql(u8, arg, "--arc")) {
                declare_arc = true;
            } else if (std.mem.eql(u8, arg, "--seq")) {
                seq = try self.parseI32(try self.flagVal(args, &i, "--seq"));
                seq_given = true;
            } else if (std.mem.eql(u8, arg, "--priority")) {
                priority = try self.parseI32(try self.flagVal(args, &i, "--priority"));
            } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
                verbose = true;
            } else {
                return self.unknownFlag(arg);
            }
        }

        const the_title = title orelse {
            try self.write("trk: add needs a \"<title>\" — every other argument here is a flag.\n" ++
                "       A title that really does start with '-' has to be reworded; trk has no `--` terminator.\n");
            return error.MissingArgument;
        };
        if (isBlank(the_title)) {
            try self.write("trk: add: the title is blank — a task needs a title\n");
            return error.UsageError;
        }
        try self.refuseLineBreak("add", "title", the_title);
        if (seq_given and in_arc == null) {
            try self.write("trk: add: --seq orders a task within an arc and needs --in <arc>; without it the value would be dropped\n");
            return error.UsageError;
        }

        // Resolve referenced ids BEFORE minting, so a bad --in/--needs fails
        // without leaving a half-built task in the log.
        const arc_id: ?Ulid = if (in_arc) |a| try self.resolve(a) else null;
        // `--in` must name an already-declared arc, checked here (not left to
        // the `.in` append below) so the failure happens BEFORE minting —
        // same "no half-built task in the log" reasoning as --needs.
        if (arc_id) |a| {
            if (!self.store.isArc(a)) {
                var ab: [ulid.len]u8 = undefined;
                const as = try self.shortId(a, &ab);
                try self.print(
                    "trk: refusing: {s} is not a declared arc — declare it first with `trk arc {s}` (or `trk add --arc`), then retry\n",
                    .{ as, as },
                );
                return error.UndeclaredArc;
            }
        }
        var need_ids = try self.gpa.alloc(Ulid, needs.items.len);
        defer self.gpa.free(need_ids);
        for (needs.items, 0..) |n, idx| need_ids[idx] = try self.resolve(n);

        // Neither --in nor --arc: the task lands in no arc. Decided BEFORE
        // minting so the hard-error path (config add.arcless = "error") never
        // leaves a half-built task in the log.
        const has_arc = arc_id != null or declare_arc;
        if (!has_arc and self.store.config.add_arcless_error) {
            try self.write(
                "trk: refusing: this task would land in no arc (neither --in nor --arc given) — " ++
                    "pass one, or set add.arcless to \"warn\" in .tracker/config.json to downgrade this to a warning\n",
            );
            return error.NoArc;
        }

        const id = ulid.mint(self.io);
        // Freeze the short id NOW, before `id` exists in the store, so the
        // collision check is against the pre-add id set (mintShortId's
        // contract) — then carry it in the add event so it's persisted
        // forever (Task.short), never recomputed.
        var short_buf: [ulid.len]u8 = undefined;
        const short = try self.mintShortId(id, &short_buf);
        const tag_slice = tags.items;
        // One batch: the task lands whole or not at all (`add T --in A --needs A`
        // is refused as a cycle with no T left behind in A).
        var evs: std.ArrayList(model.Event) = .empty;
        defer evs.deinit(self.gpa);
        try evs.append(self.gpa, .{ .add = .{ .id = id, .title = the_title, .body = body, .tags = tag_slice, .short = short } });
        if (priority) |p| try evs.append(self.gpa, .{ .setPriority = .{ .id = id, .priority = p } });
        if (arc_id) |a| try evs.append(self.gpa, .{ .in = .{ .task = id, .arc = a, .seq = seq } });
        if (declare_arc) try evs.append(self.gpa, .{ .arcDeclare = .{ .id = id, .declared = true } });
        for (need_ids) |to| try evs.append(self.gpa, .{ .dep = .{ .from = id, .to = to } });
        for (docs.items) |d| {
            const ref = splitDocRef(d);
            try evs.append(self.gpa, .{ .docref = .{ .id = id, .doc_id = ref.doc_id, .section_id = ref.section_id } });
        }
        try self.appendBatch(evs.items);

        // Arc-less warning goes to the SEPARATE `warn` buffer (stderr), never
        // `out` (stdout) — `out` is exactly the scriptable ULID and nothing else.
        if (!has_arc) {
            var sb: [ulid.len]u8 = undefined;
            try self.warn.print(self.gpa, "trk: warning: {s} \"{s}\" is in no arc (pass --in <arc> or --arc)\n", .{ try self.shortId(id, &sb), the_title });
        }
        for (tag_slice) |tg| try self.warnDeprecatedArcTag(id, tg);

        // Quiet by default: print ONLY the full ULID so `ID=$(trk add ...)` is
        // scriptable with no parsing. `-v`/`--verbose` gives the friendly form.
        if (verbose) {
            var sb: [ulid.len]u8 = undefined;
            try self.print("added {s}  ({s})\n", .{ try self.shortId(id, &sb), &id.text });
        } else {
            try self.print("{s}\n", .{&id.text});
        }
    }

    // ----------------------------------------------------------- dep

    /// `trk dep <id> --needs <id> [--needs <id> ...]`
    ///
    /// ONE positional, the rest flagged. The asymmetry IS the guard: two bare
    /// positionals of the same type can be swapped by accident, and the swap
    /// produces a VALID edge pointing the wrong way — wrong DAG, wrong ready
    /// frontier, no error (task 01M0QKHWQ). You cannot swap two things when
    /// only one of them is spellable positionally.
    fn cmdDep(self: *Cli, args: []const []const u8) Error!void {
        const p = try self.parseNeedsArgs("dep", args);
        defer self.gpa.free(p.prereqs);
        const from = p.needer;
        // One batch: a refused edge writes none of them.
        const evs = try self.gpa.alloc(model.Event, p.prereqs.len);
        defer self.gpa.free(evs);
        for (p.prereqs, evs) |to, *ev| ev.* = .{ .dep = .{ .from = from, .to = to } };
        try self.appendBatch(evs);
        var fb: [ulid.len]u8 = undefined;
        var tb: [ulid.len]u8 = undefined;
        for (p.prereqs) |to| try self.print("{s} now needs {s}\n", .{ try self.shortId(from, &fb), try self.shortId(to, &tb) });
    }

    /// The direction-explicit argument shape shared by `dep` and `undep`:
    /// `<needer> --needs <prereq> [--needs <prereq> ...]`. Repeats are allowed
    /// for the same reason `trk add --needs` allows them — wiring several
    /// prerequisites is one thought, not N commands.
    fn parseNeedsArgs(
        self: *Cli,
        verb: []const u8,
        args: []const []const u8,
    ) Error!struct { needer: Ulid, prereqs: []Ulid } {
        if (args.len == 0) {
            try self.print("trk: usage: trk {s} <id> --needs <id>\n", .{verb});
            return error.MissingArgument;
        }
        if (args[0].len > 0 and args[0][0] == '-') return self.unknownFlag(args[0]);
        var prereqs: std.ArrayList(Ulid) = .empty;
        errdefer prereqs.deinit(self.gpa);
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--needs")) {
                try prereqs.append(self.gpa, try self.resolve(try self.flagVal(args, &i, "--needs")));
            } else if (std.mem.startsWith(u8, arg, "--")) {
                return self.unknownFlag(arg);
            } else {
                // The legacy `trk <verb> A B` form. Hard-errored, not accepted:
                // tolerating it would keep the exact footgun this shape exists
                // to close, and the fix is one word long.
                try self.print(
                    "trk: `trk {s} {s} {s}` — the two-positional form was REMOVED because the argument " ++
                        "order silently inverted the edge.\n       Name the direction: trk {s} {s} --needs {s}\n",
                    .{ verb, args[0], arg, verb, args[0], arg },
                );
                return error.UsageError;
            }
        }
        if (prereqs.items.len == 0) {
            try self.print("trk: {s} needs a --needs <id> (trk {s} {s} --needs <id>)\n", .{ verb, verb, args[0] });
            return error.MissingArgument;
        }
        return .{ .needer = try self.resolve(args[0]), .prereqs = try prereqs.toOwnedSlice(self.gpa) };
    }

    /// Print the refusal for `from needs to` closing a cycle. Covers both
    /// shapes the store rejects: a plain needs cycle (A->B->...->A) and a
    /// self-wait mediated by arc membership (e.g. `to` is an arc `from` is
    /// itself a member of); "to already depends on from" is literally true
    /// either way, so one message serves both.
    fn printDepCycle(self: *Cli, from: Ulid, to: Ulid) Error!void {
        var fb: [ulid.len]u8 = undefined;
        var tb: [ulid.len]u8 = undefined;
        const fs = try self.shortId(from, &fb);
        const ts = try self.shortId(to, &tb);
        try self.print(
            "trk: refusing: {s} needs {s} would close a cycle — {s} already (directly or transitively) depends on {s}, so {s} would wait on itself forever\n",
            .{ fs, ts, ts, fs, fs },
        );
    }

    /// The `in` twin of `printDepCycle`, without `cmdIn`'s argument-order hint.
    fn printInCycle(self: *Cli, task: Ulid, arc: Ulid) Error!void {
        var tb: [ulid.len]u8 = undefined;
        var ab: [ulid.len]u8 = undefined;
        const ts = try self.shortId(task, &tb);
        const as = try self.shortId(arc, &ab);
        try self.print(
            "trk: refusing: {s} in {s} would close a cycle — {s} already (directly or transitively) needs {s}, so {s} would wait on itself forever (it can never finish while depending on a member that's waiting on it)\n",
            .{ ts, as, ts, as, as },
        );
    }

    /// Write `evs` as ONE all-or-nothing batch (`Store.appendBatch`). A cycle
    /// refusal names the edge that closed it, then returns the same error
    /// `depOne` does; nothing is written and nothing changes in memory.
    fn appendBatch(self: *Cli, evs: []const model.Event) Error!void {
        self.store.appendBatch(evs) catch |e| {
            if (e == error.DependencyCycle) {
                if (self.store.refused_index) |ri| switch (evs[ri]) {
                    .dep => |x| try self.printDepCycle(x.from, x.to),
                    .in => |x| try self.printInCycle(x.task, x.arc),
                    else => {},
                };
            }
            return e;
        };
    }

    fn depOne(self: *Cli, from: Ulid, to: Ulid) Error!void {
        var fb: [ulid.len]u8 = undefined;
        var tb: [ulid.len]u8 = undefined;
        try self.appendBatch(&.{.{ .dep = .{ .from = from, .to = to } }});
        try self.print("{s} now needs {s}\n", .{ try self.shortId(from, &fb), try self.shortId(to, &tb) });
    }

    // ----------------------------------------------------------- undep

    /// `trk undep <id> --needs <id>` — same argument shape as `dep`, so undoing
    /// an edge is the same sentence with one verb changed.
    fn cmdUndep(self: *Cli, args: []const []const u8) Error!void {
        const p = try self.parseNeedsArgs("undep", args);
        defer self.gpa.free(p.prereqs);
        var fb: [ulid.len]u8 = undefined;
        var tb: [ulid.len]u8 = undefined;
        for (p.prereqs) |to| {
            var existed = false;
            for (try self.store.needsFrom(p.needer)) |e| {
                if (e.to.eql(to)) existed = true;
            }
            try self.store.append(.{ .undep = .{ .from = p.needer, .to = to } });
            if (existed) {
                try self.print("{s} no longer needs {s}\n", .{ try self.shortId(p.needer, &fb), try self.shortId(to, &tb) });
            } else {
                try self.print("{s} did not need {s} (no such edge in this tree; removal recorded)\n", .{ try self.shortId(p.needer, &fb), try self.shortId(to, &tb) });
            }
        }
    }

    // ----------------------------------------------------------- in

    fn cmdIn(self: *Cli, args: []const []const u8) Error!void {
        if (args.len > 0 and args[0].len > 0 and args[0][0] == '-') return self.unknownFlag(args[0]);
        if (args.len < 2) {
            try self.write("trk: usage: trk in <task> <arc> [--seq <n>]\n");
            return error.UsageError;
        }
        const task = try self.resolve(args[0]);
        const arc = try self.resolve(args[1]);
        var seq: i32 = 0;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--seq")) {
                seq = try self.parseI32(try self.flagVal(args, &i, "--seq"));
            } else {
                return self.unknownFlag(args[i]);
            }
        }
        // A task cannot be a member of itself. Caught explicitly (rather than
        // left to the generic cycle-detector, which WOULD also reject it, but
        // with a confusing "X already needs X" message) so the diagnosis is
        // immediate and unambiguous.
        if (task.eql(arc)) {
            var tb: [ulid.len]u8 = undefined;
            const ts = try self.shortId(task, &tb);
            try self.print("trk: refusing: {s} cannot be a member of itself\n", .{ts});
            return error.DependencyCycle;
        }
        self.store.append(.{ .in = .{ .task = task, .arc = arc, .seq = seq } }) catch |e| {
            if (e == error.DependencyCycle) {
                var tb: [ulid.len]u8 = undefined;
                var ab: [ulid.len]u8 = undefined;
                const ts = try self.shortId(task, &tb);
                const as = try self.shortId(arc, &ab);
                // The mirror of cmdDep's rejection: this membership would
                // close the SAME combined self-wait graph from the other
                // side — `task` already (directly or transitively) needs
                // `arc`, so making it a member too means `arc` can never
                // drain (it's waiting on a member that's waiting on it).
                // The single most common real-world cause of THIS specific
                // rejection is a swapped argument order (`trk in <arc>
                // <task>` instead of `<task> <arc>`) landing on top of an
                // edge the swap already created — so the hint is worth the
                // line even though it isn't always the cause.
                try self.print(
                    "trk: refusing: {s} in {s} would close a cycle — {s} already (directly or transitively) needs {s}, so {s} would wait on itself forever (it can never finish while depending on a member that's waiting on it)\n" ++
                        "trk: hint: if this looks backwards, double check argument order — it's `trk in <task> <arc>`, not <arc> <task>. `trk unin {s} {s}` removes a wrongly-directed edge.\n",
                    .{ ts, as, ts, as, as, ts, as },
                );
                return error.DependencyCycle;
            }
            if (e == error.UndeclaredArc) {
                var tb: [ulid.len]u8 = undefined;
                var ab: [ulid.len]u8 = undefined;
                const ts = try self.shortId(task, &tb);
                const as = try self.shortId(arc, &ab);
                // `arc` has never been declared (`trk arc`/`trk add --arc`)
                // — `in` no longer mints one on the fly (01KYTFRD7). The
                // single most common real-world cause is the SAME
                // argument-order slip cmdDep/the cycle branch above warn
                // about: `trk in <arc> <task>` instead of `<task> <arc>`,
                // where the intended arc ends up in the TASK position and
                // the intended task — never declared — ends up where an arc
                // is required.
                try self.print(
                    "trk: refusing: {s} is not a declared arc — declare it first with `trk arc {s}` (or `trk add --arc`), then retry `trk in {s} {s}`\n" ++
                        "trk: hint: if this looks backwards, double check argument order — it's `trk in <task> <arc>`, not <arc> <task>.\n",
                    .{ as, as, ts, as },
                );
                return error.UndeclaredArc;
            }
            return e;
        };
        var tb: [ulid.len]u8 = undefined;
        var ab: [ulid.len]u8 = undefined;
        try self.print("{s} in arc {s} (seq {d})\n", .{ try self.shortId(task, &tb), try self.shortId(arc, &ab), seq });
    }

    // ----------------------------------------------------------- unin

    fn cmdUnin(self: *Cli, args: []const []const u8) Error!void {
        if (args.len > 0 and args[0].len > 0 and args[0][0] == '-') return self.unknownFlag(args[0]);
        if (args.len != 2) {
            try self.write("trk: usage: trk unin <task> <arc>\n");
            return error.UsageError;
        }
        const task = try self.resolve(args[0]);
        const arc = try self.resolve(args[1]);
        const existed = (try self.store.arcSeq(task, arc)) != null;
        try self.store.append(.{ .unin = .{ .task = task, .arc = arc } });
        var tb: [ulid.len]u8 = undefined;
        var ab: [ulid.len]u8 = undefined;
        if (existed) {
            try self.print("{s} no longer in {s}\n", .{ try self.shortId(task, &tb), try self.shortId(arc, &ab) });
        } else {
            try self.print("{s} was not in {s} (no such edge in this tree; removal recorded)\n", .{ try self.shortId(task, &tb), try self.shortId(arc, &ab) });
        }
    }

    // ----------------------------------------------------------- arc

    /// If `tg` is the DEPRECATED `arc:<slug>` marker, nudge to stderr steering
    /// new usage at `trk arc`/`trk add --arc` instead — the whole point of
    /// unifying arc-ness is that nothing should keep silently writing the old,
    /// cosmetic marker. `Store.isArc` still HONORS an already-written tag
    /// read-only (back-compat: an un-migrated repo's arcs keep working); this
    /// is the write-path guard that stops NEW ones from accumulating. Never
    /// blocks the write (a warning, not an error) — the tag is still valid
    /// input, just steered away from.
    fn warnDeprecatedArcTag(self: *Cli, id: Ulid, tg: []const u8) Error!void {
        if (!std.mem.startsWith(u8, tg, "arc:")) return;
        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);
        try self.warn.print(
            self.gpa,
            "trk: warning: {s}: tag \"{s}\" is the DEPRECATED arc marker — use `trk arc {s}` (or `trk add --arc`) instead; `trk migrate-arcs` converts existing ones\n",
            .{ sid, tg, sid },
        );
    }

    /// Turn a nature conflict from `Store.append` into a message naming both
    /// natures and the way out. Shared by every `arcDeclare` call site in
    /// `cmdArc`, so none of them can fail silently (`main.zig` treats
    /// `DecisionNotArc` as "a clean message is already in `out`").
    fn arcDeclareFailed(self: *Cli, e: Error, sid: []const u8) Error {
        if (e == error.DecisionNotArc) {
            self.print(
                "trk: {s} is a DECISION, and a decision cannot also be an arc root. An arc contains " ++
                    "work; a decision is a question about it. If the fork is resolved, rule it " ++
                    "(`trk rule {s} \"<the ruling>\"`) and file the work as its own task.\n",
                .{ sid, sid },
            ) catch |pe| return pe;
        }
        return e;
    }

    /// `trk arc <id> [--undo] [--standing [--undo]]` — declare (or, with
    /// --undo, retract) <id> as an arc root independent of `in` membership;
    /// `--standing` additionally marks it a STANDING arc (a perpetual
    /// category, never a `next` close-out candidate — see `Store.isStanding`).
    /// See `Store.isArc`.
    fn cmdArc(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) {
            try self.write("trk: usage: trk arc <id> [--undo] [--standing [--undo]]\n");
            return error.UsageError;
        }
        const id = try self.resolve(args[0]);
        var undo = false;
        var standing = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--undo")) {
                undo = true;
            } else if (std.mem.eql(u8, args[i], "--standing")) {
                standing = true;
            } else {
                return self.unknownFlag(args[i]);
            }
        }
        var sb: [ulid.len]u8 = undefined;

        if (standing and undo) {
            // Clear JUST the standing mark; leave the arc declaration intact.
            try self.store.append(.{ .arcStanding = .{ .id = id, .standing = false } });
            try self.print("{s} standing mark retracted (still an arc)\n", .{try self.shortId(id, &sb)});
            return;
        }
        if (standing) {
            // Standing implies arc-ness: declare in the same act (idempotent
            // last-write-wins if already declared).
            self.store.append(.{ .arcDeclare = .{ .id = id, .declared = true } }) catch |e|
                return self.arcDeclareFailed(e, try self.shortId(id, &sb));
            try self.store.append(.{ .arcStanding = .{ .id = id, .standing = true } });
            try self.print("{s} declared an arc and marked standing\n", .{try self.shortId(id, &sb)});
            return;
        }

        self.store.append(.{ .arcDeclare = .{ .id = id, .declared = !undo } }) catch |e|
            return self.arcDeclareFailed(e, try self.shortId(id, &sb));
        if (undo) {
            // Retracting the arc declaration also clears any orphaned standing
            // mark — a task that is no longer (declared) an arc has no
            // business staying "standing" (no-op if it never was one).
            try self.store.append(.{ .arcStanding = .{ .id = id, .standing = false } });
            try self.print("{s} arc declaration retracted\n", .{try self.shortId(id, &sb)});
        } else {
            try self.print("{s} declared an arc\n", .{try self.shortId(id, &sb)});
        }
    }

    // ----------------------------------------------------------- migrate-decisions, migrate-arcs

    /// `trk migrate-decisions --from-tag <tag> [--dry-run]` — graduate a repo's
    /// legacy decision CONVENTION into the mechanism (01M2VFX26).
    ///
    /// Two jobs, and it NEVER guesses which sentence of a body is the fork.
    ///
    /// 1. SPLIT each task carrying `<tag>`. Those tasks are CARRIERS — work and
    ///    fork in one body — so simply declaring one a decision would let `rule`
    ///    close unbuilt work. Instead it mints a decision node, wires
    ///    `raises{original, D}`, leaves the original alone as work, and strips
    ///    the tag. D is a SCAFFOLD: its title names the task it came from and
    ///    its body is empty, for a human to write the actual question into. No
    ///    body text is copied or parsed. This split is precisely what lets
    ///    `cmdRule` be unconditional — no `--keep-open`, no behaviour keyed on
    ///    the target's nature.
    ///
    /// 2. REPORT prose forks: body lines matching the legacy markers
    ///    (`store.legacy_decision_markers`, plus `<tag>` itself) on tasks that
    ///    carry no tag. Those are the forks nothing else can find, and nothing
    ///    else ever will — `archive`'s guard is gone. It FILES NOTHING from a
    ///    scan; the operator reads the report and runs `trk decision`. That this
    ///    scan is opt-in, one-shot and human-reviewed is exactly what makes
    ///    archaeology acceptable here and not on every archive run.
    ///
    /// Re-runnable, which is also how lanes forked from a pre-migration base are
    /// handled: they keep appending the legacy tag, so the orchestrator re-runs
    /// this after integrating. A second run finds no tags and is a no-op.
    ///
    /// No default tag: trk ships no project's vocabulary.
    fn cmdMigrateDecisions(self: *Cli, args: []const []const u8) Error!void {
        var from_tag: ?[]const u8 = null;
        var dry_run = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--from-tag")) {
                from_tag = try self.flagVal(args, &i, "--from-tag");
            } else if (std.mem.eql(u8, args[i], "--dry-run")) {
                dry_run = true;
            } else {
                return self.unknownFlag(args[i]);
            }
        }
        const tag = from_tag orelse {
            try self.write(
                "trk: migrate-decisions needs --from-tag <tag> — the tag THIS repo used to mark a fork\n" ++
                    "       awaiting a call (e.g. `--from-tag scott-decision`). trk ships no default: the\n" ++
                    "       convention is the repo's, not the tool's.\n",
            );
            return error.MissingArgument;
        };

        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);

        // Pass 1: split the tagged carriers.
        var split: usize = 0;
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (!hasTag(t, tag)) continue;
            // Already split by an earlier run (idempotence): the carrier keeps
            // no tag, so this only fires on a tag re-added by a merged lane.
            var sb: [ulid.len]u8 = undefined;
            const sid = try self.shortId(id, &sb);
            if (dry_run) {
                try self.print("would split {s}  {s}\n", .{ sid, t.title });
                split += 1;
                continue;
            }

            var title_buf: std.ArrayList(u8) = .empty;
            defer title_buf.deinit(self.gpa);
            try title_buf.print(self.gpa, "Decision raised by {s}: {s}", .{ sid, t.title });

            const d = ulid.mint(self.io);
            var db: [ulid.len]u8 = undefined;
            const short = try self.mintShortId(d, &db);
            try self.appendBatch(&.{
                .{ .add = .{ .id = d, .title = title_buf.items, .short = short } },
                .{ .decisionDeclare = .{ .id = d, .declared = true } },
                .{ .raises = .{ .task = id, .decision = d } },
                .{ .untag = .{ .id = id, .tag = tag } },
            });

            var db2: [ulid.len]u8 = undefined;
            try self.print("split {s}  {s}\n      -> decision {s} (write the question into it)\n", .{
                sid, t.title, try self.shortId(d, &db2),
            });
            split += 1;
        }

        // Pass 2: find prose forks. REPORT ONLY — the tool cannot know which
        // sentence is the fork, and guessing is the failure this whole
        // mechanism exists to end.
        var markers: std.ArrayList([]const u8) = .empty;
        defer markers.deinit(self.gpa);
        try markers.appendSlice(self.gpa, tracker.store.legacy_decision_markers);
        try markers.append(self.gpa, tag);

        var prose_tasks: usize = 0;
        var prose_lines: usize = 0;
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (t.body.len == 0) continue;
            if (self.store.isDecision(id)) continue; // already structured
            var hits: usize = 0;
            var lines = std.mem.splitScalar(u8, t.body, '\n');
            while (lines.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0) continue;
                for (markers.items) |m| {
                    if (m.len == 0 or !containsSubCI(line, m)) continue;
                    if (hits == 0) {
                        var sb: [ulid.len]u8 = undefined;
                        try self.print("\nprose fork? {s}  {s}\n", .{ try self.shortId(id, &sb), t.title });
                        prose_tasks += 1;
                    }
                    hits += 1;
                    prose_lines += 1;
                    try self.print("    {s}\n", .{line});
                    break;
                }
            }
        }

        try self.print(
            "\ntrk: migrate-decisions: {d} tagged task(s) {s}; {d} line(s) across {d} task(s) look like a fork in prose.\n",
            .{ split, if (dry_run) "would be split" else "split", prose_lines, prose_tasks },
        );
        if (prose_tasks != 0) {
            try self.write(
                "  Those are REPORTED, never filed: only you know which sentence is the fork, and\n" ++
                    "  guessing is the failure this mechanism exists to end. For each real one:\n" ++
                    "    trk decision \"<the question>\" --from <id> [--blocks <id>]\n" ++
                    "  Nothing else will find these again — `archive` no longer scans bodies.\n",
            );
        }
        if (split != 0 and !dry_run) {
            try self.write(
                "  Each split decision is a SCAFFOLD: write the real question into it with\n" ++
                    "  `trk edit <id> --title \"<the question>\"`, and wire what waits on it with\n" ++
                    "  `trk dep <blocked-id> --needs <decision-id>`.\n",
            );
        }
    }

    /// `trk migrate-arcs` — one-time-but-idempotent backfill onto real
    /// `arcDeclare` events, in two independent passes:
    ///
    ///   1. Every legacy `arc:<slug>` tag → `arcDeclare` + strip the tag
    ///      (pre-existing).
    ///   2. Every id that is an arc ONLY because some task carries a direct
    ///      `in` edge naming it (01KYTFRD7, 2026-07-30 — added the same day
    ///      `Store.isArc`'s in-edge inference was deleted). This pass is what
    ///      makes deleting that inference SAFE rather than merely bypassed:
    ///      it backfills a real declaration for every arc that existed
    ///      because of it, so `isArc`'s answer for every arc that existed
    ///      BEFORE this landed is unchanged after — only a brand-new,
    ///      never-declared `in` target is affected going forward (and that
    ///      is now refused at `append`, not silently minted).
    ///
    /// Safe to re-run: pass 1 finds nothing once tags are stripped, pass 2
    /// finds nothing once every in-edge target carries a declaration — both
    /// are structural idempotency, not a separate "already migrated" check.
    fn cmdMigrateArcs(self: *Cli, args: []const []const u8) Error!void {
        if (args.len != 0) {
            if (args[0].len > 0 and args[0][0] == '-') return self.unknownFlag(args[0]);
            try self.write("trk: migrate-arcs takes no arguments\n");
            return error.UsageError;
        }
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);

        var migrated: usize = 0;

        // Pass 1: legacy `arc:` tags.
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (!hasArcTag(t)) continue;
            var arc_tags: std.ArrayList([]const u8) = .empty;
            defer arc_tags.deinit(self.gpa);
            for (t.tags.items) |tg| {
                if (std.mem.startsWith(u8, tg, "arc:")) try arc_tags.append(self.gpa, try self.gpa.dupe(u8, tg));
            }
            defer for (arc_tags.items) |tg| self.gpa.free(tg);
            if (arc_tags.items.len == 0) continue;

            var mig: std.ArrayList(model.Event) = .empty;
            defer mig.deinit(self.gpa);
            try mig.append(self.gpa, .{ .arcDeclare = .{ .id = id, .declared = true } });
            for (arc_tags.items) |tg| try mig.append(self.gpa, .{ .untag = .{ .id = id, .tag = tg } });
            try self.appendBatch(mig.items);

            var sb: [ulid.len]u8 = undefined;
            try self.print("migrated {s}  {s}  (declared; stripped {d} arc: tag(s))\n", .{
                try self.shortId(id, &sb), t.title, arc_tags.items.len,
            });
            migrated += 1;
        }

        // Pass 2: every UNIQUE `in.arc` id not already declared (by config,
        // by pass 1 above, or from before this migration ever ran). Iterates
        // `self.store.ins` directly — the same field the CLI already reaches
        // into elsewhere (render/tree) — rather than adding a new Store
        // query for a one-time migration pass.
        var seen: std.AutoHashMapUnmanaged([ulid.len]u8, void) = .empty;
        defer seen.deinit(self.gpa);
        for (self.store.ins.items) |e| {
            const gop = try seen.getOrPut(self.gpa, e.arc.text);
            if (gop.found_existing) continue;
            if (self.store.declared_arcs.contains(e.arc.text)) continue;

            try self.store.append(.{ .arcDeclare = .{ .id = e.arc, .declared = true } });

            var sb: [ulid.len]u8 = undefined;
            const title = if (self.store.get(e.arc)) |t| t.title else "";
            try self.print("migrated {s}  {s}  (declared; was in-edge-inferred only)\n", .{
                try self.shortId(e.arc, &sb), title,
            });
            migrated += 1;
        }

        if (migrated == 0) {
            try self.write("migrate-arcs: nothing to migrate\n");
        } else {
            try self.print("migrate-arcs: {d} task(s) migrated\n", .{migrated});
        }
    }

    // ----------------------------------------------------------- migrate-shorts

    /// `trk migrate-shorts [--min <n>]` — one-time-but-idempotent: freeze
    /// every task with no persisted `short` yet at its CURRENT dynamically-
    /// computed short id (a `setShort` event), so it never again moves on a
    /// future add/archive/compact. Safe to re-run: a task already frozen (and
    /// already >= `--min`, if given) is skipped, so a settled repo finds
    /// nothing.
    ///
    /// LIMITATION (stated here and in the help text): a freshly-frozen value
    /// is whatever `shortId` computes RIGHT NOW. If an earlier `compact`
    /// already shortened/changed a task's displayed prefix, that pre-compact
    /// value was never recorded anywhere and cannot be recovered — the
    /// current computed value is the only recoverable baseline.
    ///
    /// `--min <n>` is the one-time REPAIR path: every task (frozen or not) is
    /// frozen at `max(its current short length, n)`, collision-checked like
    /// any mint. Without `--min`, an already-frozen short is NEVER touched
    /// (today's default, unchanged); `--min` is the one exception that
    /// deliberately LENGTHENS an already-frozen short when it's shorter than
    /// `n` — this changes an id a prior run already froze, so it is gated
    /// behind the explicit flag and meant to be run once, on purpose (e.g. to
    /// bring a repo's ids up to a length that matches what's already been
    /// written down elsewhere).
    fn cmdMigrateShorts(self: *Cli, args: []const []const u8) Error!void {
        var min_len: ?usize = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--min")) {
                const m = try self.parseUsize(try self.flagVal(args, &i, "--min"));
                if (m < min_short or m > ulid.len) {
                    try self.print("trk: --min must be between {d} and {d} (the shortest id trk accepts, and a full id), got {d}\n", .{ min_short, ulid.len, m });
                    return error.UsageError;
                }
                min_len = m;
            } else {
                return self.unknownFlag(args[i]);
            }
        }

        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);

        var frozen: usize = 0;
        var lengthened: usize = 0;
        for (ids) |id| {
            const t = self.store.get(id).?;
            var sb: [ulid.len]u8 = undefined;

            if (t.short) |s| {
                const min_l = min_len orelse continue; // no --min: never re-touch a frozen short
                if (s.len >= min_l) continue; // already long enough
                // Repair: lengthen this already-frozen short to >= min_l
                // (still collision-checked — it may need to extend further).
                const longer = shortestPrefix(id, ids, min_l, .display_self, &sb);
                try self.store.append(.{ .setShort = .{ .id = id, .short = longer } });
                try self.print("lengthened {s} -> {s}  {s}\n", .{ s, longer, t.title });
                lengthened += 1;
                continue;
            }

            // Never frozen: freeze at max(the natural unambiguous floor, --min).
            const floor = @max(min_short, min_len orelse min_short);
            const short = shortestPrefix(id, ids, floor, .display_self, &sb);
            try self.store.append(.{ .setShort = .{ .id = id, .short = short } });
            try self.print("froze {s}  {s}\n", .{ short, t.title });
            frozen += 1;
        }

        if (frozen == 0 and lengthened == 0) {
            try self.write("migrate-shorts: nothing to migrate (every task already has a frozen short" ++
                " long enough)\n");
        } else {
            try self.print(
                "migrate-shorts: froze {d} new task(s), lengthened {d} existing short(s) — note this " ++
                    "is a best-effort baseline: any id already changed by an earlier `compact` cannot be " ++
                    "recovered to a prior value; going forward these ids are stable.\n",
                .{ frozen, lengthened },
            );
        }
    }

    /// `mcp-serve` never reaches dispatch from the real binary: main.zig starts
    /// the server before any store is loaded. This only answers a direct call.
    fn cmdMcpServe(self: *Cli, args: []const []const u8) Error!void {
        if (args.len > 0) return self.unknownFlag(args[0]);
        try self.write("trk: mcp-serve is started by the trk binary itself (`trk mcp-serve`), not from within a command\n");
        return error.UsageError;
    }

    // ----------------------------------------------------------- state

    const despite_hold_misuse = "trk: --despite-hold only applies to `claimed`: a hold refuses nothing else\n";

    fn cmdState(self: *Cli, args: []const []const u8) Error!void {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(self.gpa);
        var holder: ?[]const u8 = null;
        var opts: Store.WriteOpts = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--holder")) {
                holder = try self.flagVal(args, &i, "--holder");
            } else if (std.mem.eql(u8, args[i], "--despite-hold")) {
                opts.despite_hold = true;
            } else if (std.mem.startsWith(u8, args[i], "--")) {
                return self.unknownFlag(args[i]);
            } else {
                try pos.append(self.gpa, args[i]);
            }
        }
        if (pos.items.len < 2) {
            try self.write("trk: usage: trk state <id>... <open|claimed|submitted|done|blocked|dropped> [--holder <who>] [--despite-hold]\n");
            return error.UsageError;
        }
        const id_args = pos.items[0 .. pos.items.len - 1];
        const state_arg = pos.items[pos.items.len - 1];

        // The state goes LAST. A state word among the ids is a misplaced
        // state, never an id (no state name is valid id text: each has an
        // I, L, O or U), so say usage rather than "no task matches 'done'".
        for (id_args) |a| if (State.fromString(a) != null) {
            try self.write("trk: usage: trk state <id>... <open|claimed|submitted|done|blocked|dropped> [--holder <who>] [--despite-hold]\n");
            return error.UsageError;
        };

        // One id: the original sequential flow, whose first problem is the
        // only one reported (a single-id call has nothing else to combine).
        if (id_args.len == 1) {
            const id = try self.resolve(id_args[0]);
            const st = State.fromString(state_arg) orelse {
                try self.print("trk: '{s}' is not a state (open|claimed|submitted|done|blocked|dropped)\n", .{state_arg});
                return error.BadState;
            };
            var sb: [ulid.len]u8 = undefined;
            const sid = try self.shortId(id, &sb);
            if (holder != null and st != .claimed) {
                try self.write("trk: --holder only applies to `claimed` (the lease)\n");
                return error.UsageError;
            }
            if (opts.despite_hold and st != .claimed) {
                try self.write(despite_hold_misuse);
                return error.UsageError;
            }
            if (st == .claimed and (holder == null or holder.?.len == 0)) {
                try self.print(
                    "trk: `claimed` is the lease and needs --holder <who> (trk state {s} claimed --holder <lane>). " ++
                        "If you meant \"this commit completes it\", that is `trk state {s} submitted`.\n",
                    .{ sid, sid },
                );
                return error.HolderRequired;
            }
            self.store.appendBatchWith(&.{.{ .setState = .{ .id = id, .state = st, .holder = holder } }}, opts) catch |e| {
                try self.printStateRefusal(id, sid, st, holder, e);
                return e;
            };
            try self.printStateLine(sid, st, holder);
            return;
        }

        // Several ids: gather EVERY problem (unresolvable ids, a bad state
        // word, holder misuse, per-id refusals) into one report, and write
        // nothing unless there is none.
        var ids: std.ArrayList(Ulid) = .empty;
        defer ids.deinit(self.gpa);
        var first_err: ?Error = null;
        var refused: usize = 0;
        for (id_args) |a| {
            const id = self.resolve(a) catch |e| {
                if (e == error.OutOfMemory or e == error.WriteFailed) return e;
                first_err = first_err orelse e;
                refused += 1;
                continue;
            };
            // A repeated id (or two spellings of one) is written once: both
            // would be the same transition, so dropping the echo is lossless.
            var seen = false;
            for (ids.items) |s| {
                if (s.eql(id)) seen = true;
            }
            if (!seen) try ids.append(self.gpa, id);
        }
        const st_opt = State.fromString(state_arg);
        if (st_opt == null) {
            try self.print("trk: '{s}' is not a state (open|claimed|submitted|done|blocked|dropped)\n", .{state_arg});
            first_err = first_err orelse error.BadState;
        } else if (holder != null and st_opt.? != .claimed) {
            try self.write("trk: --holder only applies to `claimed` (the lease)\n");
            first_err = first_err orelse error.UsageError;
        } else if (st_opt.? == .claimed and (holder == null or holder.?.len == 0)) {
            try self.write("trk: `claimed` is the lease and needs --holder <who> (trk state <id>... claimed --holder <lane>). " ++
                "If you meant \"this commit completes it\", that is `submitted`.\n");
            first_err = first_err orelse error.HolderRequired;
        }
        if (opts.despite_hold and st_opt != null and st_opt.? != .claimed) {
            try self.write(despite_hold_misuse);
            first_err = first_err orelse error.UsageError;
        }

        var changes: std.ArrayList(Store.StateChange) = .empty;
        defer changes.deinit(self.gpa);
        if (st_opt) |st| {
            for (ids.items) |id| {
                self.store.checkSetState(id, st, holder, opts) catch |e| {
                    var sb: [ulid.len]u8 = undefined;
                    try self.printStateRefusal(id, try self.shortId(id, &sb), st, holder, e);
                    refused += 1;
                    first_err = first_err orelse e;
                    continue;
                };
                try changes.append(self.gpa, .{ .id = id, .state = st, .holder = holder });
            }
        }
        if (first_err) |e| {
            try self.print("trk: {d} of {d} refused; nothing written\n", .{ refused, id_args.len });
            return e;
        }
        const st = st_opt.?;
        self.store.appendSetStates(changes.items, opts) catch |e| {
            // Refused under the lock (a non-session caller, or a state that moved
            // between the check above and the write): name each id as the
            // single-id path does.
            for (ids.items) |id| {
                self.store.checkSetState(id, st, holder, opts) catch |e2| {
                    var sb: [ulid.len]u8 = undefined;
                    try self.printStateRefusal(id, try self.shortId(id, &sb), st, holder, e2);
                    refused += 1;
                };
            }
            if (refused > 0 or e == error.LogChanged)
                try self.print("trk: {d} of {d} refused; nothing written\n", .{ refused, id_args.len });
            // `ids` is de-duplicated above, so the store's DuplicateId cannot occur.
            return @errorCast(e);
        };
        for (ids.items) |id| {
            var sb: [ulid.len]u8 = undefined;
            try self.printStateLine(try self.shortId(id, &sb), st, holder);
        }
    }

    fn printStateLine(self: *Cli, sid: []const u8, st: State, holder: ?[]const u8) Error!void {
        if (holder) |h|
            try self.print("{s} -> {s} (held by {s})\n", .{ sid, st.toString(), h })
        else
            try self.print("{s} -> {s}\n", .{ sid, st.toString() });
    }

    /// The message for a refused `setState`; unknown errors print nothing and
    /// are the caller's to propagate.
    fn printStateRefusal(self: *Cli, id: Ulid, sid: []const u8, st: State, holder: ?[]const u8, e: anyerror) Error!void {
        if (e == error.DecisionNotWork) {
            try self.print(
                "trk: {s} is a DECISION, not work — it cannot be {s}. A decision is a question " ++
                    "awaiting a ruling; resolve it with `trk rule {s} \"<the ruling>\"`, which records " ++
                    "the answer and closes it.\n",
                .{ sid, st.toString(), sid },
            );
            return;
        }
        if (e != error.ClaimRequiresOpen and e != error.ArcHeld) return;
        const from = self.store.get(id).?.state;
        // Every refusal names `submitted`: writing `claimed` to mean
        // completion was the standing habit before the lease existed.
        switch ((try self.store.claimRefusalFor(id, holder orelse "")) orelse return) {
            .already_claimed => try self.print(
                "trk: {s} is already claimed by {s}. If you meant \"this commit completes it\", " ++
                    "that is now `trk state {s} submitted`.\n",
                .{ sid, self.store.get(id).?.holder orelse "(unknown holder)", sid },
            ),
            .already_submitted => try self.print(
                "trk: {s} is already submitted (awaiting verification); `claimed` is now the lease, " ++
                    "not completion. Nothing to do if you meant completion.\n",
                .{sid},
            ),
            .finished, .blocked => try self.print(
                "trk: {s} is {s}; only an open task can be claimed (the lease). If you meant " ++
                    "\"this commit completes it\", that is `trk state {s} submitted`.\n",
                .{ sid, from.toString(), sid },
            ),
            .arc_held => {
                const held = try self.store.heldArcsOf(self.gpa, id, &.{});
                defer self.gpa.free(held);
                try self.print("trk: {s} cannot be claimed (arc_held): it is in ", .{sid});
                for (held, 0..) |a, i| {
                    var sb: [ulid.len]u8 = undefined;
                    try self.print("{s}arc {s} \"{s}\", held by {s}", .{ if (i == 0) "" else "; ", try self.shortId(a, &sb), self.store.get(a).?.title, self.store.arcHolder(a).? });
                }
                try self.write(". A held arc's members are its holder's to hand out; in a shell, `trk state ... --despite-hold` overrides.\n");
            },
        }
    }

    // ----------------------------------------------------------- release

    /// `trk release <id> [--holder <h>]` / `trk release <id>... --holder <h>` /
    /// `trk release --holder <h>`. Every release event names the holder it
    /// releases (the task's CURRENT holder for the by-id form), because the fold
    /// applies it only while that holder still holds the task: see `Op.release`.
    fn cmdRelease(self: *Cli, args: []const []const u8) Error!void {
        var id_args: std.ArrayList([]const u8) = .empty;
        defer id_args.deinit(self.gpa);
        var holder: ?[]const u8 = null;
        var json = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--holder")) {
                holder = try self.flagVal(args, &i, "--holder");
            } else if (std.mem.eql(u8, args[i], "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, args[i], "--")) {
                return self.unknownFlag(args[i]);
            } else {
                try id_args.append(self.gpa, args[i]);
            }
        }
        const no_holder = holder == null or holder.?.len == 0;
        const by_list = id_args.items.len > 1 or json;
        if (if (by_list) no_holder or id_args.items.len == 0 else no_holder and id_args.items.len == 0) {
            try self.write("trk: usage: trk release <id> [--holder <who>] | trk release <id>... --holder <who> [--json] | trk release --holder <who>\n");
            if (by_list and no_holder) try self.write("trk: releasing by list needs --holder: each id is released only while that holder has it. Nothing was written.\n");
            return error.UsageError;
        }
        if (by_list) return self.releaseList(id_args.items, holder.?, json);
        const id_arg: ?[]const u8 = if (id_args.items.len == 1) id_args.items[0] else null;

        if (id_arg) |a| {
            const id = try self.resolve(a);
            const t = self.store.get(id).?;
            var sb: [ulid.len]u8 = undefined;
            const sid = try self.shortId(id, &sb);
            if (t.state != .claimed or t.holder == null) {
                try self.print("release: {s} is {s}, not claimed — nothing to release\n", .{ sid, t.state.toString() });
                return;
            }
            const current = t.holder.?;
            if (holder) |h| if (!std.mem.eql(u8, h, current)) {
                try self.print("trk: {s} is held by {s}, not {s} — not releasing\n", .{ sid, current, h });
                return error.LeaseHolderMismatch;
            };
            try self.store.append(.{ .release = .{ .id = id, .holder = current } });
            try self.print("{s} -> open (released from {s})\n", .{ sid, current });
            return;
        }

        const h = holder.?;
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);
        var released: usize = 0;
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (t.state != .claimed) continue;
            const cur = t.holder orelse continue;
            if (!std.mem.eql(u8, cur, h)) continue;
            try self.store.append(.{ .release = .{ .id = id, .holder = h } });
            var sb: [ulid.len]u8 = undefined;
            try self.print("{s} -> open (released from {s})  {s}\n", .{ try self.shortId(id, &sb), h, t.title });
            released += 1;
        }
        if (released == 0) try self.print("release: nothing claimed by {s}\n", .{h});
    }

    /// `trk release <id>... --holder <h>`: release every id `h` still holds as
    /// one batch, and report the others without touching them. Deliberately not
    /// all-or-nothing (design.md "Releasing a named subset").
    fn releaseList(self: *Cli, id_args: []const []const u8, h: []const u8, json: bool) Error!void {
        const Row = struct {
            /// Null = unknown.
            id: ?Ulid = null,
            typed: []const u8,
            result: enum { released, not_held, held_by_other, unknown },
            /// Why, for the text line: the task's state, or `resolve`'s answer.
            why: []const u8 = "",
            holder: []const u8 = "",
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rows: std.ArrayList(Row) = .empty;
        var evs: std.ArrayList(model.Event) = .empty;
        // Strings are copied: the batch may catch up and re-fold a task.
        args: for (id_args) |a| {
            const mark = self.out.items.len;
            const r = self.resolveOrCompacted(a) catch |e| switch (e) {
                error.NoSuchId, error.AmbiguousId, error.BadId, error.UnknownFlag => {
                    const why = try arena.dupe(u8, std.mem.trimEnd(u8, self.out.items[mark..], "\n"));
                    self.out.shrinkRetainingCapacity(mark);
                    try rows.append(arena, .{ .typed = a, .result = .unknown, .why = why });
                    continue;
                },
                else => return e,
            };
            const id = switch (r) {
                .live => |id| id,
                .compacted => |tb| tb.id,
            };
            // Two spellings of one task are one row.
            for (rows.items) |x| if (x.id != null and x.id.?.eql(id)) continue :args;
            var row: Row = .{ .id = id, .typed = a, .result = .not_held, .why = "compacted" };
            if (r == .live) {
                const t = self.store.get(id).?;
                row.why = t.state.toString();
                if (t.state == .claimed) if (t.holder) |cur| {
                    row.holder = try arena.dupe(u8, cur);
                    row.result = if (std.mem.eql(u8, cur, h)) .released else .held_by_other;
                };
            }
            if (row.result == .released) try evs.append(arena, .{ .release = .{ .id = id, .holder = h } });
            try rows.append(arena, row);
        }
        try self.appendBatch(evs.items);

        var other: usize = 0;
        var unknown: usize = 0;
        if (json) try self.write("[");
        for (rows.items, 0..) |row, n| {
            var sb: [ulid.len]u8 = undefined;
            const sid: ?[]const u8 = if (row.id) |id| try self.shortId(id, &sb) else null;
            if (json) {
                try self.write(if (n == 0) "{\"id\":" else ",{\"id\":");
                try self.writeJsonString(if (row.id) |*id| &id.text else row.typed);
                try self.write(",\"short\":");
                if (sid) |x| try self.writeJsonString(x) else try self.write("null");
                try self.print(",\"result\":\"{s}\"", .{@tagName(row.result)});
                if (row.result == .held_by_other) {
                    try self.write(",\"holder\":");
                    try self.writeJsonString(row.holder);
                }
                try self.write("}");
            }
            switch (row.result) {
                .released => if (!json) try self.print("{s} -> open (released from {s})\n", .{ sid.?, h }),
                .not_held => if (!json) try self.print("release: {s} is {s}, not claimed \u{2014} nothing to release\n", .{ sid.?, row.why }),
                // The failures go to stderr whatever stdout carries.
                .held_by_other => {
                    other += 1;
                    try self.warn.print(self.gpa, "trk: {s} held_by_other: held by {s}, not {s} \u{2014} not releasing\n", .{ sid.?, row.holder, h });
                },
                .unknown => {
                    unknown += 1;
                    try self.warn.print(self.gpa, "trk: '{s}' unknown: {s}\n", .{ row.typed, row.why });
                },
            }
        }
        if (json) try self.write("]\n");
        if (other != 0) return error.LeaseHolderMismatch;
        if (unknown != 0) return error.NoSuchId;
    }

    // ----------------------------------------------------------- compact

    /// `trk compact` — rewrite the snapshot from current in-memory state and
    /// truncate the log. Prints a one-line summary on success, plus a named
    /// report of any ghost ids it GC'd (see `Store.compact`): those are the one
    /// thing here a human may want to act on, so they are never folded into the
    /// count alone.
    fn cmdCompact(self: *Cli, args: []const []const u8) Error!void {
        var dry_run = false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--dry-run")) {
                dry_run = true;
            } else {
                return self.unknownFlag(a);
            }
        }
        if (dry_run) return self.compactDryRun();
        const result = self.store.compact() catch |e| {
            if (e == error.CompactVerifyFailed) {
                try self.print(
                    "trk: compact REFUSED — round-trip self-verify found {d} diverged id(s) after the " ++
                        "rewrite. The pre-compact snapshot.jsonl/log.jsonl were RESTORED byte-for-byte; " ++
                        "nothing was lost:\n",
                    .{self.store.diverged_on_verify.items.len},
                );
                for (self.store.diverged_on_verify.items) |id|
                    try self.print("    {s}\n", .{&id.text});
                try self.write(
                    "  This should never happen — it means compact's own rewrite (or the reload that\n" ++
                        "  checks it) produced a different result for a live task than the state it started\n" ++
                        "  from. Inspect each id above (`trk show <id>` / `trk log <id>`) before re-running\n" ++
                        "  compact; a copy of the pre-compact files also lives under .tracker/backup/.\n",
                );
            }
            return e;
        };
        // `compact` re-scans `ghost_tasks` itself, so the list read below is the
        // set it actually GC'd, not a stale load-time one.
        try self.warnUnpinnedAttrs();
        try self.print(
            "compacted: {d} events -> {d} live tasks, log truncated\n",
            .{ result.log_events_before, result.live_tasks },
        );
        if (result.tombstoned != 0)
            try self.print(
                "  {d} GC'd task(s) entombed in .tracker/{s} — their ids still RESOLVE:\n" ++
                    "  `trk show <id>` reports each COMPACTED (exit 2), never \"no such task\".\n",
                .{ result.tombstoned, tracker.store.tombstones_name },
            );
        if (result.ghosts != 0) {
            try self.print(
                "  {d} ghost id(s) GC'd (no `add` event anywhere in the fold — not tasks, the\n" ++
                    "  residue of events about ids that no longer exist). {d} log line(s) moved to\n" ++
                    "  .tracker/{s}, nothing destroyed:\n",
                .{ result.ghosts, result.quarantined_lines, tracker.store.quarantine_name },
            );
            for (self.store.ghost_tasks.items) |id|
                try self.print("    {s}\n", .{&id.text});
            try self.write(
                "  If a snapshot was clobbered and these were real tasks, restore\n" ++
                    "  .tracker/snapshot.jsonl from git and append the quarantine file back onto\n" ++
                    "  .tracker/log.jsonl — the ids still match.\n",
            );
        }
    }

    /// `trk compact --dry-run` — name every task this compact WOULD collect, and
    /// write nothing (01M1FMNSZ).
    ///
    /// The gap it closes: trk's compaction rules were written about task-to-task
    /// references — `needs` edges, arcs, citations inside other task bodies — all
    /// of which trk can see and reason about. They say nothing about ids cited
    /// from files OUTSIDE the tracker, which trk cannot see and which are, in a
    /// real project, load-bearing: a registry column, a source comment, a design
    /// doc, a commit message. Measured: four `scenarios/registry.tsv` rows on the
    /// Enix side ended up holding ids that resolved to nothing, and `git log -S`
    /// proved all three ids were honestly cited in the very commits that landed
    /// their rows. Not typos — collected work.
    ///
    /// trk cannot own that problem: it would have to know its consumers. What it
    /// can do is make the moment VISIBLE and let the caller grep its own tree
    /// first, which is where the knowledge actually lives. So: a read-only
    /// listing, on demand, from the same `collectableRows` the real run uses —
    /// never a second implementation that could disagree with it.
    ///
    /// The tombstone index (01M2M2K1J) already made the AFTER side survivable:
    /// every id below still resolves after the compact, `trk show` reports it
    /// COMPACTED (exit 2) with title and end-state, and the footer names the
    /// git command that brings the body back. This is the BEFORE side — the one
    /// that lets an external citation be updated while the task is still there
    /// to read.
    fn compactDryRun(self: *Cli) Error!void {
        // `compact` re-scans ghosts before deciding; so must this, or the
        // preview and the run could classify the same id differently.
        try self.store.collectGhostTasks();
        const rows = try self.store.collectableRows(self.gpa, 0);
        defer self.gpa.free(rows);

        if (rows.len == 0) {
            try self.write("trk: compact --dry-run: nothing to collect — no dropped, archived or ghost task in this store.\n");
            return;
        }
        try self.print("trk: compact --dry-run: {d} task(s) WOULD be collected. Nothing was written.\n", .{rows.len});
        for (rows) |tb| {
            try self.print("  {s}  {s:<9}  {s}\n", .{
                tb.short orelse &tb.id.text,
                tb.reason.token(),
                if (tb.title.len != 0) tb.title else "(title not recorded)",
            });
            try self.print("      {s}\n", .{&tb.id.text});
        }
        try self.write(
            "  Each id above still RESOLVES after the compact — it is entombed in .tracker/" ++
                tracker.store.tombstones_name ++ " first,\n" ++
                "  and `trk show <id>` then reports it COMPACTED (exit 2) with its title and end state.\n" ++
                "  Its final body is kept in .tracker/" ++ tracker.store.tombstone_bodies_name ++ " and `trk show` prints it. If anything\n" ++
                "  OUTSIDE the tracker cites one of these — a registry column, a source comment, a design\n" ++
                "  doc — grep for it now, while the task is still here to read. trk cannot see those\n" ++
                "  citations, so it cannot check them for you.\n",
        );
    }

    /// Warn (to stderr, never stdout) when `.tracker/.gitattributes` is absent or
    /// missing one of its pins. Called from `compact` — the verb which CREATES
    /// `snapshot.jsonl`/`quarantine.jsonl` and writes `tombstones.jsonl` — and
    /// from `tombstones --rebuild`, the other verb that writes
    /// `tombstones.jsonl` (and can be the FIRST thing ever to, in a store that
    /// has never run `compact`). Each is the exact moment one of these
    /// whole-file-or-append-but-must-not-union files comes into existence or
    /// changes, so each is where a missing pin needs to surface.
    ///
    /// The claim is deliberately narrow. THIS CHECK never shells out to git —
    /// `stale` and `tombstones --rebuild`'s own history scan do, but this
    /// function, even called from the latter, does not — so it cannot ask what
    /// attributes are actually in EFFECT (a parent
    /// `.gitattributes`, `.git/info/attributes` and `core.attributesFile` all
    /// feed that, and reimplementing git's resolution would be worse than not
    /// checking). What it can check is its OWN file, so a missing one says
    /// "absent, and here is what it would do" rather than "your repo is wrong" —
    /// a repo that pins these at the root is correct too, just not visibly so
    /// from here.
    fn warnUnpinnedAttrs(self: *Cli) Error!void {
        const sd = tracker.store.tracker_subdir;
        const ga = tracker.store.gitattributes_name;
        var sub = self.dir.openDir(self.io, sd, .{}) catch return;
        defer sub.close(self.io);

        const bytes = sub.readFileAlloc(self.io, ga, self.gpa, .unlimited) catch {
            try self.warn.print(
                self.gpa,
                "trk: warning: {s}/{s} is absent. {s} and {s} are whole-file baselines that " ++
                    "must NOT be union-merged (a raced compact has to surface as a conflict), and " ++
                    "{s} must be. If this repo pins them elsewhere, ignore this; otherwise run " ++
                    "`trk init` to write it.\n",
                .{ sd, ga, tracker.store.snapshot_name, tracker.store.quarantine_name, tracker.store.log_name },
            );
            return;
        };
        defer self.gpa.free(bytes);

        // Each pin as its own line, leading/trailing whitespace ignored. Matching
        // whole lines rather than substrings so a mention inside a COMMENT (this
        // file is heavily commented, and the comments name every pattern) can't
        // pass the check.
        for (tracker.store.merge_pins) |pin| {
            var found = false;
            var it = std.mem.splitScalar(u8, bytes, '\n');
            while (it.next()) |line| {
                if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), pin)) {
                    found = true;
                    break;
                }
            }
            if (!found) try self.warn.print(
                self.gpa,
                "trk: warning: {s}/{s} has no `{s}` line — re-add it or delete the file and " ++
                    "re-run `trk init`.\n",
                .{ sd, ga, pin },
            );
        }
    }

    // ----------------------------------------------------------- archive

    /// `trk archive [<term>...] [--arc <id>] [--tag <t>] [--out <path>] [--dry-run]`
    /// — graduate completed work to the changelog. Selects `done` tasks (narrowed
    /// by the same term/arc/tag filters as `list`), emits them as changelog-ready
    /// markdown bullets, then flips each to `archived` so it leaves every working
    /// view — the recorded item can never be re-emitted (structural dedup). A file
    /// target (`--out` or config) is APPENDED to, under a `## YYYY-MM-DD` run
    /// heading. `--dry-run` previews the queue on stdout without archiving — it
    /// never touches the file (an appended preview would duplicate on the real run).
    fn cmdArchive(self: *Cli, args: []const []const u8) Error!void {
        var out_path: ?[]const u8 = null;
        var dry_run = false;
        var arc_filter: ?[]const u8 = null;
        var tag_filter: ?[]const u8 = null;
        var landed_sha: ?[]const u8 = null;
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(self.gpa);
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--out")) {
                out_path = try self.flagVal(args, &i, "--out");
            } else if (findVerb("archive").?.isRemoved(flagName(args[i]))) {
                // Removed (01M5C71HG): a recognised old flag names its replacement
                // rather than reading as a typo.
                try self.print("trk: {s} was removed: archive no longer names a gate; use `--landed <sha>` to head the entry with the commit the tasks had landed by\n", .{flagName(args[i])});
                return error.UsageError;
            } else if (std.mem.eql(u8, args[i], "--landed")) {
                landed_sha = try self.flagVal(args, &i, "--landed");
            } else if (std.mem.eql(u8, args[i], "--dry-run")) {
                dry_run = true;
            } else if (std.mem.eql(u8, args[i], "--arc")) {
                arc_filter = try self.flagVal(args, &i, "--arc");
            } else if (std.mem.eql(u8, args[i], "--tag")) {
                tag_filter = try self.flagVal(args, &i, "--tag");
            } else if (std.mem.eql(u8, args[i], "--word")) {
                try words.append(self.gpa, try self.flagVal(args, &i, "--word"));
            } else if (std.mem.startsWith(u8, args[i], "--")) {
                return self.unknownFlag(args[i]);
            } else {
                // A bare id-shaped token here can ONLY be a mistake (finding 7,
                // 01M12ZG5ER): this slot is a SEARCH TERM, so a bare token that
                // looks like an id silently narrows the archive set to (almost
                // always) zero matches and reports an empty run with no error at
                // all. A search term that happens to be id-shaped is not a real
                // use case worth keeping alive at that cost.
                if (looksIdShaped(args[i])) {
                    try self.print(
                        "trk: '{s}' looks like a task id, not a search word — `trk archive` takes a " ++
                            "SEARCH TERM here, not a task to archive, so this would match nothing " ++
                            "and report an empty run. Archive by filter (--arc/--tag/<term>), or " ++
                            "close the task first and archive the whole done queue.\n",
                        .{args[i]},
                    );
                    return error.UsageError;
                }
                try words.append(self.gpa, args[i]);
            }
        }
        if (landed_sha) |l| {
            if (!looksLikeSha(l)) {
                try self.print("trk: --landed '{s}' is not a git sha (7-40 hex characters)\n", .{l});
                return error.UsageError;
            }
        }

        const arc_id: ?Ulid = if (arc_filter) |a| try self.resolve(a) else null;
        var members: ?[]Ulid = null;
        defer if (members) |m| self.gpa.free(m);
        if (arc_id) |a| members = try self.store.membersOf(self.gpa, a);

        // Collect matching DONE tasks in deterministic id order.
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);
        var matched: std.ArrayList(Ulid) = .empty;
        defer matched.deinit(self.gpa);
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (t.state != .done) continue;
            if (members) |m| if (!containsId(m, id)) continue;
            if (tag_filter) |tf| if (!hasTag(t, tf)) continue;
            if (!allWordsMatch(t, words.items, .{})) continue;
            try matched.append(self.gpa, id);
        }

        if (matched.items.len == 0) {
            try self.write("(no done tasks to archive)\n");
            return;
        }

        // NO DECISION GUARD. `archive` used to grep every closing body for
        // decision markers and refuse the run on a hit, because a fork living
        // in prose was destroyed the moment the task went `archived`. That whole
        // apparatus is gone (01M2VFX25): a fork is now its own node, so
        // archiving the task that raised it cannot bury it, and there is nothing
        // left for a body scan to protect. The scan survives exactly once, as a
        // one-shot FINDER in `trk migrate-decisions`, for prose written before
        // the mechanism existed.
        //
        // Deleted rather than demoted to a warning: this file's own argument
        // against warning was that one inside a bulk run scrolls past, and what
        // it failed to stop is permanent — so an advisory would supply assurance
        // without protection. And the guard's measured behaviour was to block
        // queues for weeks and then be worked around, which is friction, not
        // protection.
        //
        // Accepted residual, recorded in design.md rather than buried: a prose
        // fork written AFTER migration and archived is lost, with nothing to
        // catch it. The structured path exists; a tool cannot force prose to be
        // structure.

        // Build the changelog-bullet draft, GROUPED BY DESTINATION (01M2F8GBQ):
        // an explicit --out sends every task to one file, same as always;
        // otherwise each task's own tags are checked against `archive.routes`,
        // so a task whose gate/home differs from the rest of the batch (a
        // sub-library task gated differently from the main tree's, say, sitting
        // in the same done queue) lands in ITS OWN changelog, in this SAME run —
        // no manual
        // per-tag split, no ritual to remember. A repo with no `archive.routes`
        // configured always resolves to exactly one group (`archive_out`, or
        // stdout), which is byte-for-byte the prior single-destination
        // behavior. Groups are emitted in first-matched order, which is
        // deterministic because `matched` already is.
        const Group = struct {
            out: ?[]const u8,
            ids: std.ArrayList(Ulid) = .empty,
            draft: std.ArrayList(u8) = .empty,
            written: bool = false,
        };
        var groups: std.ArrayList(Group) = .empty;
        defer {
            for (groups.items) |*g| {
                g.ids.deinit(self.gpa);
                g.draft.deinit(self.gpa);
            }
            groups.deinit(self.gpa);
        }
        for (matched.items) |id| {
            const t = self.store.get(id).?;
            const dest = try self.resolveDestination(out_path, t);
            var idx: ?usize = null;
            for (groups.items, 0..) |g, gidx| {
                if (optStrEql(g.out, dest)) {
                    idx = gidx;
                    break;
                }
            }
            const gi = idx orelse blk: {
                try groups.append(self.gpa, .{ .out = dest });
                break :blk groups.items.len - 1;
            };
            try groups.items[gi].ids.append(self.gpa, id);
            try self.appendArchiveBullet(&groups.items[gi].draft, id);
        }

        // Flip to archived FIRST (unless previewing), as one batch: a refused or
        // failed flip writes no changelog bullets, and a partial flip can never
        // leave tasks `done` whose bullets were already appended (the next run
        // would emit them twice). Recoverable until `trk compact`.
        if (!dry_run) {
            const flips = try self.gpa.alloc(model.Event, matched.items.len);
            defer self.gpa.free(flips);
            for (matched.items, flips) |id, *ev| ev.* = .{ .setState = .{ .id = id, .state = .archived } };
            try self.appendBatch(flips);
        }

        // Then emit every group's draft. A real run APPENDS each
        // group to ITS file target under a dated run heading (a changelog
        // accumulates — truncating here once destroyed one); --dry-run
        // previews on stdout and never touches any file. When routing split
        // the batch into more than one destination, each stdout preview group
        // is labeled with its path so a dry run reads as more than one
        // undifferentiated list — with exactly one group (the common, no
        // `archive.routes` case) the preview is unlabeled, unchanged from
        // before this feature existed.
        var ts_buf: [32]u8 = undefined;
        const ms = Io.Timestamp.now(self.io, .real).toMilliseconds();
        const heading_date = fmtTs(ms, &ts_buf)[0..10];
        var first_err: ?Error = null;
        for (groups.items) |*g| {
            if (dry_run) {
                if (groups.items.len > 1) {
                    try self.print("-- {s} --\n", .{g.out orelse "(stdout)"});
                }
                try self.write(g.draft.items);
            } else if (g.out) |p| {
                var chunk: std.ArrayList(u8) = .empty;
                defer chunk.deinit(self.gpa);
                if (landed_sha) |ls| {
                    try chunk.print(self.gpa, "## {s} — landed at {s}\n\n", .{ heading_date, ls });
                } else {
                    try chunk.print(self.gpa, "## {s}\n\n", .{heading_date});
                }
                try chunk.appendSlice(self.gpa, g.draft.items);
                if (self.appendOutFile(p, chunk.items)) |_| {
                    g.written = true;
                } else |e| {
                    // The tasks are already archived: do not let the bullets
                    // vanish with the failed file write. Keep going so later
                    // groups (already archived too) are written or printed;
                    // the first error is returned after the loop.
                    try self.print("trk: could not append to {s}; the changelog bullets follow so they are not lost:\n", .{p});
                    try self.write(chunk.items);
                    if (first_err == null) first_err = e;
                }
            } else {
                try self.write(g.draft.items);
            }
        }

        // A summary per destination that actually received a file append (so
        // a stdout-only draft stays a clean paste, same as before this
        // feature existed).
        for (groups.items) |g| {
            const p = g.out orelse continue;
            if (dry_run) {
                try self.print("(dry run) {d} done task(s) would be archived; a real run appends to {s}\n", .{ g.ids.items.len, p });
            } else if (g.written) {
                try self.print("archived {d} task(s); appended -> {s}\n", .{ g.ids.items.len, p });
            }
        }
        if (first_err) |e| return e;
    }

    /// Resolve where task `t`'s changelog bullet belongs (01M2F8GBQ). An
    /// explicit `--out` overrides every configured route — the operator asked
    /// for one file, full stop, the same precedence `render`'s `--out`
    /// already uses. Otherwise each `archive.routes` entry names a tag and a
    /// destination; a task carrying that tag routes there. At most one
    /// configured route may match a given task: two matching is an authoring
    /// conflict in `.tracker/config.json` (which tag wins is not a runtime
    /// pick trk should make silently), so it is a hard error naming the task
    /// and both routes rather than a silent first-match. A task matching no
    /// route falls back to `archive_out` (or stdout), exactly as before
    /// `archive.routes` existed.
    fn resolveDestination(self: *Cli, out_path: ?[]const u8, t: Task) Error!?[]const u8 {
        if (out_path) |p| return p;
        // A decision routes by NATURE, not by tag (01M2VPC6K). `isDecision` is
        // structural, so nothing has to be tagged and nothing can be forgotten —
        // which is what made a tag-keyed decisions route fragile. Unset falls
        // through to the ordinary destination, so a repo that does not care
        // loses nothing; a repo whose changelog doctrine is "verified code only"
        // configures `archive.decisions_out` and keeps rulings out of it.
        if (self.store.isDecision(t.id)) {
            if (self.store.config.decisions_out) |d| return d;
        }
        var matched: ?[]const u8 = null;
        var matched_tag: ?[]const u8 = null;
        for (self.store.config.archive_routes) |route| {
            if (!hasTag(t, route.tag)) continue;
            if (matched) |_| {
                try self.print(
                    "trk: '{s}' matches two configured archive routes ('{s}' -> {s} and " ++
                        "'{s}' -> {s}) -- archive.routes in .tracker/config.json must route each " ++
                        "task to exactly one destination\n",
                    .{ t.title, matched_tag.?, matched.?, route.tag, route.out },
                );
                return error.UsageError;
            }
            matched = route.out;
            matched_tag = route.tag;
        }
        return matched orelse self.store.config.archive_out;
    }

    /// Heuristic (finding 7, 01M12ZG5ER's flag surface): does `s` plausibly
    /// look like a ULID or a frozen/dynamic short-id (Crockford base32,
    /// case-insensitive, no I/L/O/U, length in a short-id's plausible range)?
    /// Used only to refuse a bare positional in `archive`'s arg list that would
    /// otherwise silently fall through to the title/body/tag search filter. Its
    /// original occasion — a second id typed after
    /// `--allow-buried-decisions-for` — is gone with that flag (01M2VFX25), but
    /// the hazard it names is not: `archive` takes a SEARCH TERM there, so
    /// `trk archive <id>` reads as "archive everything matching this text",
    /// matches nothing, and reports an empty run with no error at all.
    ///
    /// The Crockford-alphabet test ALONE is far too loose to hang a hard error
    /// on (01M13JXWS): the alphabet's only exclusions are I/L/O/U, so ordinary
    /// English words of 9+ letters routinely satisfy it — `statement`,
    /// `namespace`, `webserver`, `watermark`, `regressed`, `parameters`,
    /// `assessment`, `management` were all rejected, which made `trk archive
    /// statement` a hard failure on archive's ONLY search surface. The leading
    /// character settles it structurally rather than by degree: a trk id is a
    /// ULID or a prefix of one, and a ULID's first character encodes the top 5
    /// bits of a 48-bit millisecond timestamp — `0` for every id mintable
    /// before roughly the year 3084 — so a real id ALWAYS starts with a digit
    /// and no English word ever does.
    ///
    /// With that gate in place the hard error stays the right response, and
    /// deliberately so: a digit-leading Crockford token of 9+ characters in
    /// archive's positional slot is a misplaced or mistyped id essentially
    /// every time. Demoting it to "just treat an unresolvable one as a search
    /// term" was considered and rejected — a TYPO'd id is the likeliest
    /// remaining case, and that rule would turn it back into a silent
    /// zero-match archive run, which is the exact failure the error closed.
    fn looksIdShaped(s: []const u8) bool {
        if (s.len < min_short_mint or s.len > ulid.len) return false;
        if (!std.ascii.isDigit(s[0])) return false;
        for (s) |c| {
            const u = std.ascii.toUpper(c);
            const is_digit = u >= '0' and u <= '9';
            const is_letter = u >= 'A' and u <= 'Z' and u != 'I' and u != 'L' and u != 'O' and u != 'U';
            if (!is_digit and !is_letter) return false;
        }
        return true;
    }

    /// One changelog-draft bullet for a graduated task: `- <title> #tags
    /// (doc#sec) (<short-id>)`. No checkbox — it is completed; the short id is
    /// kept for traceability back to the tracker/log.
    fn appendArchiveBullet(self: *Cli, buf: *std.ArrayList(u8), id: Ulid) Error!void {
        const gpa = self.gpa;
        const t = self.store.get(id).?;
        // A DECISION's record is its RULING, and the ruling lives in the body —
        // the title is only the question (01M2VPC6K). Graduating one on the
        // ordinary bullet published the question and discarded the answer, which
        // for a decision is the whole value of the node: verified end-to-end,
        // after rule -> archive -> compact the ruling text was in ZERO bytes of
        // `.tracker/` and the changelog said `- which way? (01M2VPP4VD)`.
        //
        // A decision is disposable BECAUSE the answer lands here. Most forks are
        // "implement it way A or B", where the code that results carries the
        // answer and the node has no further job; the few that constrain FUTURE
        // work get promoted to docs/design.md by hand, which is a judgment no
        // tool should make. Either way nothing is lost by graduating, provided
        // the ruling is what graduates.
        if (self.store.isDecision(id)) {
            // Title and ruling go through the same escaping as `render`: the
            // changelog is markdown too, and a `<` there swallows every entry
            // after it just the same (01M3F4JTG).
            try buf.print(gpa, "- **", .{});
            try escapeInline(gpa, buf, t.title);
            try buf.print(gpa, "**\n", .{});
            const ruling = std.mem.trimEnd(u8, t.body, " \t\r\n");
            if (ruling.len != 0) {
                try self.writeMarkdownBody(buf, ruling, "  ");
            } else {
                try buf.print(gpa, "  (no ruling recorded)\n", .{});
            }
            var db: [ulid.len]u8 = undefined;
            try buf.print(gpa, "  ({s})\n", .{try self.shortId(id, &db)});
            return;
        }
        try buf.print(gpa, "- ", .{});
        try escapeInline(gpa, buf, t.title);
        try self.writeTagsAndDocrefs(gpa, buf, t);
        var sb: [ulid.len]u8 = undefined;
        try buf.print(gpa, " ({s})\n", .{try self.shortId(id, &sb)});
    }

    // ----------------------------------------------------------- doc

    /// `trk config set <key> <json>` / `trk config unset <key>` — change one
    /// key of `.tracker/config.json` through `tracker.store.editConfig`, then
    /// write the whole file atomically and reload the config.
    fn cmdConfig(self: *Cli, args: []const []const u8) Error!void {
        const config_usage = "trk: usage: trk config set <key> <json-value> | trk config unset <key>\n";
        if (args.len == 0) {
            try self.write(config_usage);
            return error.UsageError;
        }
        const sub_cmd = args[0];
        const value: ?[]const u8 = if (std.mem.eql(u8, sub_cmd, "set")) blk: {
            if (args.len != 3) {
                try self.write(config_usage);
                return error.UsageError;
            }
            break :blk args[2];
        } else if (std.mem.eql(u8, sub_cmd, "unset")) blk: {
            if (args.len != 2) {
                try self.write(config_usage);
                return error.UsageError;
            }
            break :blk null;
        } else {
            try self.print("trk: config: unknown subcommand '{s}' (set|unset)\n", .{sub_cmd});
            return error.UnknownCommand;
        };
        const key = args[1];
        const sd = tracker.store.tracker_subdir;
        const cfg = tracker.store.config_name;
        var sub = self.dir.openDir(self.io, sd, .{}) catch {
            try self.print("trk: config: no {s}/ here (run `trk init` first)\n", .{sd});
            return error.UsageError;
        };
        defer sub.close(self.io);
        const old: ?[]u8 = sub.readFileAlloc(self.io, cfg, self.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => null,
            else => {
                try self.print("trk: config: cannot read {s}/{s}\n", .{ sd, cfg });
                return error.WriteFailed;
            },
        };
        defer if (old) |o| self.gpa.free(o);
        const edit = tracker.store.editConfig(self.gpa, old, key, value) catch |e| {
            switch (e) {
                error.ConfigMalformed => try self.print("trk: config: {s}/{s} is not a JSON object; nothing changed\n", .{ sd, cfg }),
                error.BadConfigKey => try self.print("trk: config: '{s}' is not a dotted key (no empty segments)\n", .{key}),
                error.BadConfigValue => try self.print("trk: config: '{s}' is not JSON (quote a string: '\"text\"')\n", .{value.?}),
                error.ConfigKeyNotObject => try self.print("trk: config: a parent of '{s}' is not an object; nothing changed\n", .{key}),
                error.OutOfMemory => return error.OutOfMemory,
            }
            return error.UsageError;
        };
        defer self.gpa.free(edit.text);
        if (!edit.changed) {
            try self.print("{s} is not set; {s}/{s} unchanged\n", .{ key, sd, cfg });
            return;
        }
        try self.store.atomicWrite(sub, cfg, edit.text);
        try self.store.loadConfig();
        if (value) |v| {
            try self.print("{s} = {s} in {s}/{s}\n", .{ key, v, sd, cfg });
        } else {
            try self.print("{s} removed from {s}/{s}\n", .{ key, sd, cfg });
        }
    }

    /// `trk doc <set|list|resolve> ...` — doc-id registry commands.
    fn cmdDoc(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) {
            try self.write("trk: doc needs a subcommand: set, unset, list, resolve\n");
            return error.UsageError;
        }
        const sub = args[0];
        const rest = args[1..];
        if (std.mem.eql(u8, sub, "set")) return self.cmdDocSet(rest);
        if (std.mem.eql(u8, sub, "unset")) return self.cmdDocUnset(rest);
        if (std.mem.eql(u8, sub, "list")) return self.cmdDocList(rest);
        if (std.mem.eql(u8, sub, "resolve")) return self.cmdDocResolve(rest);
        try self.print("trk: doc: unknown subcommand '{s}' (set|unset|list|resolve)\n", .{sub});
        return error.UnknownCommand;
    }

    /// `trk doc set <doc_id> <path>` — register/update a doc_id → path.
    fn cmdDocSet(self: *Cli, args: []const []const u8) Error!void {
        if (args.len != 2) {
            try self.write("trk: usage: trk doc set <doc_id> <path>\n");
            return error.UsageError;
        }
        const doc_id = args[0];
        const path = args[1];
        if (path.len == 0) {
            try self.write("trk: doc set: the path is empty — that would unregister the doc; use `trk doc unset <doc_id>` for that\n");
            return error.UsageError;
        }
        // `#` separates a doc id from its section in a cite (`doc#section`), so
        // an id containing one could never be named again.
        if (std.mem.findScalar(u8, doc_id, '#') != null) {
            try self.print("trk: doc set: the doc id '{s}' contains '#', which separates a doc id from its section in `doc#section` — it could never be cited\n", .{doc_id});
            return error.UsageError;
        }
        try self.store.append(.{ .setDocPath = .{ .doc_id = doc_id, .path = path } });
        try self.print("doc {s} -> {s}\n", .{ doc_id, path });
    }

    /// `trk doc unset <doc_id>` — unregister a doc_id. Emits the empty-path
    /// tombstone the fold removes the mapping on. Idempotent: unsetting an
    /// unregistered id is a no-op append, like `untag`/`undep`.
    fn cmdDocUnset(self: *Cli, args: []const []const u8) Error!void {
        if (args.len != 1) {
            try self.write("trk: usage: trk doc unset <doc_id>\n");
            return error.UsageError;
        }
        const doc_id = args[0];
        try self.store.append(.{ .setDocPath = .{ .doc_id = doc_id, .path = "" } });
        try self.print("doc {s} unregistered\n", .{doc_id});
    }

    /// `trk doc list` — print all doc_id -> path entries, sorted by doc_id.
    fn cmdDocList(self: *Cli, args: []const []const u8) Error!void {
        if (args.len != 0) {
            try self.write("trk: doc list takes no arguments\n");
            return error.UsageError;
        }
        const n = self.store.doc_paths.count();
        if (n == 0) {
            try self.write("(no doc paths registered)\n");
            return;
        }
        // Collect keys and sort for deterministic output.
        const doc_ids = try self.gpa.alloc([]const u8, n);
        defer self.gpa.free(doc_ids);
        var it = self.store.doc_paths.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) doc_ids[i] = k.*;
        std.sort.pdq([]const u8, doc_ids, {}, Store.lessThanStr);
        for (doc_ids) |doc_id| {
            const path = self.store.doc_paths.get(doc_id).?;
            try self.print("{s}  ->  {s}\n", .{ doc_id, path });
        }
    }

    /// `trk doc resolve <doc_id>` — print the path, non-zero exit if unregistered.
    fn cmdDocResolve(self: *Cli, args: []const []const u8) Error!void {
        if (args.len != 1) {
            try self.write("trk: usage: trk doc resolve <doc_id>\n");
            return error.UsageError;
        }
        const doc_id = args[0];
        if (self.store.docPath(doc_id)) |path| {
            try self.print("{s}\n", .{path});
        } else {
            try self.print("trk: doc '{s}' is not registered\n", .{doc_id});
            return error.NoSuchId;
        }
    }

    // ----------------------------------------------------------- next

    /// `--kind` filter: which natures a row may have. Empty = no restriction.
    /// A live row is `decision` if declared one, `arc` if an arc root, else
    /// `task` (a node that is both matches either kind). A tombstone keeps the
    /// decision flag but no arc-root flag, so it is `decision` or `task`.
    const KindSet = struct {
        task: bool = false,
        decision: bool = false,
        arc: bool = false,

        fn active(k: KindSet) bool {
            return k.task or k.decision or k.arc;
        }

        fn admits(k: KindSet, store: *Store, id: Ulid) bool {
            if (!k.active()) return true;
            const d = store.isDecision(id);
            const a = store.isArc(id);
            return (d and k.decision) or (a and k.arc) or (!d and !a and k.task);
        }

        fn admitsTomb(k: KindSet, is_decision: bool) bool {
            if (!k.active()) return true;
            return if (is_decision) k.decision else k.task;
        }
    };

    /// `--in title|body|tags` (repeatable, or comma-separated). The first
    /// `--in` replaces the all-fields default; later ones add to it.
    fn parseIn(self: *Cli, search: *Search, seen: *bool, val: []const u8) Error!void {
        if (!seen.*) {
            seen.* = true;
            search.title = false;
            search.body = false;
            search.tags = false;
        }
        var it = std.mem.splitScalar(u8, val, ',');
        while (it.next()) |raw| {
            const v = std.mem.trim(u8, raw, " ");
            if (std.mem.eql(u8, v, "title")) {
                search.title = true;
            } else if (std.mem.eql(u8, v, "body")) {
                search.body = true;
            } else if (std.mem.eql(u8, v, "tags")) {
                search.tags = true;
            } else {
                try self.print("trk: --in '{s}' is not a field (title, body or tags)\n", .{v});
                return error.UsageError;
            }
        }
    }

    /// Search-flag consistency (01M6RFY2C): an empty or whitespace-only term
    /// would match every row (compacted ones included), and `--in`, `--any` and
    /// `--snippet` all act on positive search terms, so each without one is a
    /// usage error rather than a silent no-op.
    fn checkSearch(self: *Cli, search: Search, in_seen: bool, words: []const []const u8, not_words: []const []const u8) Error!void {
        for ([2][]const []const u8{ words, not_words }) |list| {
            for (list) |w| {
                if (std.mem.trim(u8, w, " \t\r\n").len == 0) {
                    try self.write("trk: an empty search term matches everything; give a non-empty <term>\n");
                    return error.UsageError;
                }
            }
        }
        if (words.len == 0) {
            const flag: ?[]const u8 = if (search.snippet != null) "--snippet" else if (search.any) "--any" else null;
            if (flag) |fl| {
                try self.print("trk: {s} acts on search terms; give a <term> or --word\n", .{fl});
                return error.UsageError;
            }
            // `--in` also scopes `--not-word`, so either kind of term satisfies it.
            if (in_seen and not_words.len == 0) {
                try self.write("trk: --in acts on search terms; give a <term>, --word or --not-word\n");
                return error.UsageError;
            }
        }
    }

    /// Text mode's excerpt lines under a row: `    <field>: <excerpt>`.
    fn printSnips(self: *Cli, snips: []const Snip) Error!void {
        for (snips) |sn| try self.print("    {s}: {s}\n", .{ sn.field, sn.text });
    }

    /// `,"snippets":[{"field":..,"text":..}]` — only under `--snippet`, always
    /// an array (empty when nothing in scope matched).
    fn writeSnipsJson(self: *Cli, snips: []const Snip) Error!void {
        try self.write(",\"snippets\":[");
        for (snips, 0..) |sn, i| {
            if (i != 0) try self.write(",");
            try self.print("{{\"field\":\"{s}\",\"text\":", .{sn.field});
            try self.writeJsonString(sn.text);
            try self.write("}");
        }
        try self.write("]");
    }

    /// Fold a `--kind` value (comma-separated; the flag may repeat) into `kinds`.
    fn parseKinds(self: *Cli, kinds: *KindSet, val: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, val, ',');
        while (it.next()) |raw| {
            const v = std.mem.trim(u8, raw, " ");
            if (std.mem.eql(u8, v, "task")) {
                kinds.task = true;
            } else if (std.mem.eql(u8, v, "decision")) {
                kinds.decision = true;
            } else if (std.mem.eql(u8, v, "arc")) {
                kinds.arc = true;
            } else {
                try self.print("trk: '{s}' is not a kind (task, decision or arc)\n", .{v});
                return error.UsageError;
            }
        }
    }

    /// `--count` output: the bare integer, with or without `--json` (a bare
    /// integer is already a JSON document, and every MCP call is `--json`).
    fn writeCount(self: *Cli, n: usize) Error!void {
        try self.print("{d}\n", .{n});
    }

    /// `--priority` filter. `unset`/`set` test the STORED rank ("has nobody
    /// prioritised this" is about what was written); a range tests the
    /// EFFECTIVE rank, the number `next`/`list` order by (an unset task is 100,
    /// a lifted one its lifted value). Ends are inclusive and either may be
    /// open: `..10`, `50..`.
    const PrioFilter = union(enum) {
        none,
        unset,
        set,
        range: struct { lo: ?i32, hi: ?i32 },
    };

    fn parsePriority(self: *Cli, val: []const u8) Error!PrioFilter {
        const v = std.mem.trim(u8, val, " \t");
        if (std.mem.eql(u8, v, "unset")) return .unset;
        if (std.mem.eql(u8, v, "set")) return .set;
        const at = std.mem.find(u8, v, "..") orelse {
            try self.print("trk: bad --priority '{s}': use unset, set or a range <lo>..<hi> (either end may be omitted, e.g. ..10 or 50..)\n", .{val});
            return error.UsageError;
        };
        const lo_s = std.mem.trim(u8, v[0..at], " \t");
        const hi_s = std.mem.trim(u8, v[at + 2 ..], " \t");
        if (lo_s.len == 0 and hi_s.len == 0) {
            try self.write("trk: --priority range '..' has no bounds; give <lo>, <hi> or both\n");
            return error.UsageError;
        }
        const lo: ?i32 = if (lo_s.len != 0) try self.parseBound(lo_s) else null;
        const hi: ?i32 = if (hi_s.len != 0) try self.parseBound(hi_s) else null;
        if (lo != null and hi != null and lo.? > hi.?) {
            try self.print("trk: --priority range {d}..{d} is empty (lo > hi)\n", .{ lo.?, hi.? });
            return error.UsageError;
        }
        return .{ .range = .{ .lo = lo, .hi = hi } };
    }

    /// One range bound: an optional leading minus and digits only (no `_`, no
    /// `+`), within i32.
    fn parseBound(self: *Cli, b: []const u8) Error!i32 {
        const digits = if (b[0] == '-') b[1..] else b;
        const ok = digits.len != 0 and for (digits) |c| {
            if (c < '0' or c > '9') break false;
        } else true;
        if (!ok) {
            try self.print("trk: --priority bound '{s}' is not a number (digits with an optional leading minus)\n", .{b});
            return error.BadNumber;
        }
        return std.fmt.parseInt(i32, b, 10) catch {
            try self.print("trk: --priority bound '{s}' is out of range\n", .{b});
            return error.BadNumber;
        };
    }

    /// `--holder` (leased AND held by exactly this holder) and `--priority`.
    fn admitsHolderPrio(self: *Cli, t: Task, id: Ulid, holder: ?[]const u8, prio: PrioFilter) bool {
        if (holder) |h| {
            if (t.state != .claimed) return false;
            const th = t.holder orelse return false;
            if (!std.mem.eql(u8, th, h)) return false;
        }
        switch (prio) {
            .none => {},
            .unset => if (t.priority != 0) return false,
            .set => if (t.priority == 0) return false,
            .range => |r| {
                const e = self.effOf(id).rank;
                if (r.lo) |lo| if (e < lo) return false;
                if (r.hi) |hi| if (e > hi) return false;
            },
        }
        return true;
    }

    pub const CountKey = enum { state, tag, arc, holder, rank };

    fn parseCountBy(self: *Cli, val: []const u8) Error!CountKey {
        return std.meta.stringToEnum(CountKey, val) orelse {
            try self.print("trk: --count-by '{s}' is not a key (state, tag, arc, holder or rank)\n", .{val});
            return error.UsageError;
        };
    }

    /// `--count-by` groups: the rows `--count` counts, bucketed by one key.
    /// Multi-valued keys (tag, arc) count a row once per value (the EMPTY key
    /// when it has none; legacy empty tags are skipped, so it cannot collide), so those sums can
    /// exceed `--count`; state, holder and rank are
    /// single-valued and always sum to it. A compacted row's keys: state = its
    /// end state, arc = its tombstone arcs, tag/holder/rank = no value.
    const Tally = struct {
        by: CountKey,
        arena: std.heap.ArenaAllocator,
        map: std.StringArrayHashMapUnmanaged(usize) = .empty,
        arc_shorts: std.AutoHashMapUnmanaged([ulid.len]u8, []const u8) = .empty,

        fn init(gpa: std.mem.Allocator, by: CountKey) Tally {
            return .{ .by = by, .arena = std.heap.ArenaAllocator.init(gpa) };
        }

        fn deinit(ty: *Tally) void {
            ty.arena.deinit();
        }

        fn bump(ty: *Tally, key: []const u8) !void {
            const a = ty.arena.allocator();
            const gop = try ty.map.getOrPut(a, key);
            if (!gop.found_existing) {
                gop.key_ptr.* = try a.dupe(u8, key);
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* += 1;
        }

        /// The printed short of arc `id`, cached: an unfrozen one costs a scan.
        fn arcKey(ty: *Tally, cli: *Cli, id: Ulid) ![]const u8 {
            const a = ty.arena.allocator();
            const gop = try ty.arc_shorts.getOrPut(a, id.text);
            if (!gop.found_existing) {
                errdefer _ = ty.arc_shorts.remove(id.text);
                var sb: [ulid.len]u8 = undefined;
                gop.value_ptr.* = try a.dupe(u8, try cli.shortId(id, &sb));
            }
            return gop.value_ptr.*;
        }

        fn addLive(ty: *Tally, cli: *Cli, t: Task, id: Ulid) !void {
            switch (ty.by) {
                .state => try ty.bump(t.state.toString()),
                .tag => {
                    // A legacy empty tag is skipped: it would collide with the
                    // no-value key. No non-empty tag = no value.
                    var any = false;
                    for (t.tags.items) |tg| {
                        if (tg.len == 0) continue;
                        any = true;
                        try ty.bump(tg);
                    }
                    if (!any) try ty.bump("");
                },
                .arc => {
                    const arcs = try cli.store.arcsOf(cli.gpa, id);
                    defer cli.gpa.free(arcs);
                    if (arcs.len == 0) return ty.bump("");
                    for (arcs) |arc| try ty.bump(try ty.arcKey(cli, arc));
                },
                .holder => try ty.bump(if (t.state == .claimed) (t.holder orelse "") else ""),
                .rank => {
                    var buf: [16]u8 = undefined;
                    const e = cli.effOf(id);
                    // A lifted rank groups with its numeric value; `unset` is
                    // kept only for an unset task nothing lifts.
                    if (e.lifted_by == null and t.priority == 0) return ty.bump("unset");
                    try ty.bump(try std.mem.print(&buf, "{d}", .{e.rank}));
                },
            }
        }

        fn addTomb(ty: *Tally, cli: *Cli, tb: *const tracker.store.Tombstone) !void {
            switch (ty.by) {
                .state => try ty.bump(tb.reason.token()),
                .tag, .holder, .rank => try ty.bump(""),
                .arc => {
                    if (tb.arcs.len == 0) return ty.bump("");
                    for (tb.arcs) |a| {
                        var sb: [ulid.len]u8 = undefined;
                        try ty.bump(try cli.shortId(a, &sb));
                    }
                },
            }
        }

        fn keyLess(by: CountKey, x: []const u8, y: []const u8) bool {
            if (by == .rank) {
                // Numbers ascending (strongest first), then `unset`, then the
                // no-value key.
                const xn = std.fmt.parseInt(i32, x, 10) catch null;
                const yn = std.fmt.parseInt(i32, y, 10) catch null;
                if (xn != null and yn != null) return xn.? < yn.?;
                if (xn != null) return true;
                if (yn != null) return false;
                const xu = std.mem.eql(u8, x, "unset");
                const yu = std.mem.eql(u8, y, "unset");
                if (xu != yu) return xu;
            }
            return std.mem.lessThan(u8, x, y);
        }
    };

    /// `--count-by` output: `key<TAB>n` lines, or `[{"key":..,"n":..}]`,
    /// sorted by key; nothing else. Text keys escape `\\`, TAB and newline; the
    /// no-value key is empty in text (a line starting with a tab) and null in JSON.
    fn writeTally(self: *Cli, ty: *Tally, json: bool) Error!void {
        const Ctx = struct {
            keys: []const []const u8,
            by: CountKey,
            pub fn lessThan(c: @This(), a: usize, b: usize) bool {
                return Tally.keyLess(c.by, c.keys[a], c.keys[b]);
            }
        };
        ty.map.sortUnstable(Ctx{ .keys = ty.map.keys(), .by = ty.by });
        if (json) try self.write("[");
        for (ty.map.keys(), ty.map.values(), 0..) |k, n, idx| {
            if (json) {
                if (idx != 0) try self.write(",");
                try self.write("{\"key\":");
                if (k.len == 0) try self.write("null") else try self.writeJsonString(k);
                try self.print(",\"n\":{d}}}", .{n});
            } else {
                for (k) |c| switch (c) {
                    '\\' => try self.write("\\\\"),
                    '\t' => try self.write("\\t"),
                    '\n' => try self.write("\\n"),
                    else => try self.out.append(self.gpa, c),
                };
                try self.print("\t{d}\n", .{n});
            }
        }
        if (json) try self.write("]\n");
    }

    /// The filter flags `list` and `next` share: scope (`--arc`, `--kind`,
    /// `--holder`, `--priority`), search (`--word`, `--not-word`, `--not-tag`,
    /// `--in`, `--any`, `--snippet`), paging (`--limit`, `--offset`) and output
    /// shape (`--json`, `--fields`, `--no-body`, `--count`, `--count-by`).
    /// Parsed in ONE place (`parseFilter`) so the two verbs cannot drift; each
    /// verb's own flags (and its bare-positional rule) stay in its own loop.
    const Filters = struct {
        arc_filter: ?[]const u8 = null,
        limit: ?usize = null,
        json: bool = false,
        /// Search terms: each repeated `--word` AND each bare positional, ANDed.
        words: std.ArrayList([]const u8) = .empty,
        /// `--not-tag <t>` (repeatable): drop any task carrying ANY of these.
        not_tags: std.ArrayList([]const u8) = .empty,
        /// `--not-word <term>` (repeatable): drop any task whose title+body+tags
        /// contain ANY of these — the exclusion half of `--word` (01M32AJ90).
        not_words: std.ArrayList([]const u8) = .empty,
        offset: usize = 0,
        with_body: bool = true,
        kinds: KindSet = .{},
        count: bool = false,
        fields: std.ArrayList([]const u8) = .empty,
        holder_filter: ?[]const u8 = null,
        prio: PrioFilter = .none,
        count_by: ?CountKey = null,
        /// `--in`/`--any`/`--snippet`: where terms match, OR vs AND, excerpts (01M6RFY2C).
        search: Search = .{},
        in_seen: bool = false,
        /// `--unheld`: drop members of held arcs (01MARVTBM).
        unheld: bool = false,

        fn deinit(f: *Filters, gpa: std.mem.Allocator) void {
            f.words.deinit(gpa);
            f.not_tags.deinit(gpa);
            f.not_words.deinit(gpa);
            f.fields.deinit(gpa);
        }
    };

    /// Consume `args[i.*]` (and its value) if it is a shared filter flag;
    /// false leaves it for the verb's own parser.
    fn parseFilter(self: *Cli, f: *Filters, args: []const []const u8, i: *usize) Error!bool {
        const a = args[i.*];
        if (std.mem.eql(u8, a, "--arc")) {
            f.arc_filter = try self.flagVal(args, i, "--arc");
        } else if (std.mem.eql(u8, a, "--kind")) {
            try self.parseKinds(&f.kinds, try self.flagVal(args, i, "--kind"));
        } else if (std.mem.eql(u8, a, "--count")) {
            f.count = true;
        } else if (std.mem.eql(u8, a, "--holder")) {
            f.holder_filter = try self.flagVal(args, i, "--holder");
        } else if (std.mem.eql(u8, a, "--priority")) {
            f.prio = try self.parsePriority(try self.flagVal(args, i, "--priority"));
        } else if (std.mem.eql(u8, a, "--count-by")) {
            f.count_by = try self.parseCountBy(try self.flagVal(args, i, "--count-by"));
        } else if (std.mem.eql(u8, a, "--limit")) {
            f.limit = try self.parseUsize(try self.flagVal(args, i, "--limit"));
        } else if (std.mem.eql(u8, a, "--offset")) {
            f.offset = try self.parseUsize(try self.flagVal(args, i, "--offset"));
        } else if (std.mem.eql(u8, a, "--in")) {
            try self.parseIn(&f.search, &f.in_seen, try self.flagVal(args, i, "--in"));
        } else if (std.mem.eql(u8, a, "--unheld")) {
            f.unheld = true;
        } else if (std.mem.eql(u8, a, "--any")) {
            f.search.any = true;
        } else if (std.mem.eql(u8, a, "--snippet")) {
            f.search.snippet = try self.parseUsize(try self.flagVal(args, i, "--snippet"));
        } else if (std.mem.eql(u8, a, "--not-word")) {
            try f.not_words.append(self.gpa, try self.flagVal(args, i, "--not-word"));
        } else if (std.mem.eql(u8, a, "--fields")) {
            try self.parseFields(&f.fields, try self.flagVal(args, i, "--fields"), &row_keys);
        } else if (std.mem.eql(u8, a, "--no-body")) {
            f.with_body = false;
        } else if (std.mem.eql(u8, a, "--json")) {
            f.json = true;
        } else if (std.mem.eql(u8, a, "--word")) {
            try f.words.append(self.gpa, try self.flagVal(args, i, "--word"));
        } else if (std.mem.eql(u8, a, "--not-tag")) {
            try f.not_tags.append(self.gpa, try self.flagVal(args, i, "--not-tag"));
        } else return false;
        return true;
    }

    /// The cross-flag checks on a parsed `Filters`.
    fn checkFilters(self: *Cli, f: *const Filters) Error!void {
        try self.checkSearch(f.search, f.in_seen, f.words.items, f.not_words.items);
        if (f.count and f.count_by != null) {
            try self.write("trk: --count and --count-by are mutually exclusive (--count-by already reports the groups)\n");
            return error.UsageError;
        }
        if (f.holder_filter) |h| if (h.len == 0) {
            try self.write("trk: --holder needs a non-empty holder\n");
            return error.UsageError;
        };
        try self.checkFields(f.fields.items, f.json, if (f.count) "--count" else if (f.count_by != null) "--count-by" else null);
    }

    fn cmdNext(self: *Cli, args: []const []const u8) Error!void {
        // The shared filter vocabulary (`--arc`, search terms, paging, output
        // shape...) is `Filters`; below are only `next`'s own flags.
        // `--not-tag` excludes any task carrying ANY of those tags — a repo's
        // own blocker-tag vocabulary. Decisions are NOT in it: they are excluded
        // from `next` structurally (01M2VFV84), so no term is needed for them.
        var flt: Filters = .{};
        defer flt.deinit(self.gpa);
        // `--tag` (repeatable, ANY), `--view`, `--as-holder`, `--if-done` (01M5JAXKQT).
        var tags: std.ArrayList([]const u8) = .empty;
        defer tags.deinit(self.gpa);
        var view_name: ?[]const u8 = null;
        var as_holder: ?[]const u8 = null;
        var if_done_args: std.ArrayList([]const u8) = .empty;
        defer if_done_args.deinit(self.gpa);
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (try self.parseFilter(&flt, args, &i)) {
                // a shared filter flag
            } else if (std.mem.eql(u8, args[i], "--tag")) {
                try tags.append(self.gpa, try self.flagVal(args, &i, "--tag"));
            } else if (std.mem.eql(u8, args[i], "--view")) {
                view_name = try self.flagVal(args, &i, "--view");
            } else if (std.mem.eql(u8, args[i], "--as-holder")) {
                as_holder = try self.flagVal(args, &i, "--as-holder");
            } else if (std.mem.eql(u8, args[i], "--if-done")) {
                try if_done_args.append(self.gpa, try self.flagVal(args, &i, "--if-done"));
            } else if (std.mem.startsWith(u8, args[i], "--")) {
                return self.unknownFlag(args[i]);
            } else {
                try flt.words.append(self.gpa, args[i]);
            }
        }
        const arc_filter = flt.arc_filter;
        const limit = flt.limit;
        const json = flt.json;
        const words = &flt.words;
        const not_tags = &flt.not_tags;
        const not_words = &flt.not_words;
        const offset = flt.offset;
        const with_body = flt.with_body;
        const kinds = flt.kinds;
        const count = flt.count;
        const fields = &flt.fields;
        const holder_filter = flt.holder_filter;
        const prio = flt.prio;
        const count_by = flt.count_by;
        const search = flt.search;
        try self.checkFilters(&flt);
        if (kinds.decision) {
            try self.write("trk: next never holds decisions, so --kind decision is always empty and would read as \"none pending\"; use `trk list --decision --state open`\n");
            return error.UsageError;
        }
        if (holder_filter != null) {
            try self.write("trk: next never holds leased work, so --holder is always empty and would read as \"nothing leased\"; use `trk list --holder <h>`\n");
            return error.UsageError;
        }
        if (as_holder) |h| {
            if (h.len == 0) {
                try self.write("trk: --as-holder needs a non-empty holder\n");
                return error.UsageError;
            }
            if (arc_filter == null) {
                try self.write("trk: --as-holder needs --arc: it is a lease holder's view of ONE arc's frontier\n");
                return error.UsageError;
            }
        }
        const arc_id: ?Ulid = if (arc_filter) |a| try self.resolve(a) else null;
        var if_done: std.ArrayList(Ulid) = .empty;
        defer if_done.deinit(self.gpa);
        for (if_done_args.items) |a| try if_done.append(self.gpa, try self.resolve(a));

        // A named view contributes tags / not_tags; an explicit --tag overrides
        // it: it replaces the view's `tags` and lifts the view's exclusion of
        // that tag, so the tasks a view hides stay reachable on request.
        var eff_tags: []const []const u8 = tags.items;
        var eff_not: std.ArrayList([]const u8) = .empty;
        defer eff_not.deinit(self.gpa);
        if (view_name) |vn| {
            const v = self.store.viewNamed(vn) orelse return self.unknownView(vn);
            if (tags.items.len == 0) eff_tags = v.tags;
            for (v.not_tags) |nt| {
                var lifted = false;
                for (tags.items) |t| {
                    if (std.mem.eql(u8, t, nt)) lifted = true;
                }
                if (!lifted) try eff_not.append(self.gpa, nt);
            }
        }
        try eff_not.appendSlice(self.gpa, not_tags.items);

        self.eff = try self.store.effectiveRanks(self.gpa);
        defer {
            self.eff.?.deinit(self.gpa);
            self.eff = null;
        }
        const opts: Store.NextOpts = .{ .as_holder = as_holder, .arc = arc_id, .if_done = if_done.items };
        const ready = try self.store.nextWithOpts(self.gpa, &self.eff.?, opts);
        defer self.gpa.free(ready);

        // If filtering by arc, precompute its member set once.
        var members: ?[]Ulid = null;
        defer if (members) |m| self.gpa.free(m);
        if (arc_id) |a| members = if (as_holder != null)
            try self.store.membersOfNested(self.gpa, a)
        else
            try self.store.membersOf(self.gpa, a);

        if (json and !count and count_by == null) try self.write("[");
        var tally: ?Tally = if (count_by) |k| Tally.init(self.gpa, k) else null;
        defer if (tally) |*ty| ty.deinit();
        var shown: usize = 0;
        var page: Page = .{ .offset = offset, .limit = limit };
        // Rows in held arcs: those listed, or under --unheld those it dropped.
        var held_rows: HeldRows = .{};
        defer held_rows.deinit(self.gpa);
        const counting = count or count_by != null;
        for (ready) |id| {
            if (members) |m| {
                if (!containsId(m, id)) continue;
            }
            const t = self.store.get(id).?;
            if (eff_tags.len != 0 and !hasAnyTag(t, eff_tags)) continue;
            if (hasAnyTag(t, eff_not.items)) continue;
            if (!allWordsMatch(t, words.items, search)) continue;
            if (anyWordMatches(t, not_words.items, search)) continue;
            if (!kinds.admits(self.store, id)) continue;
            if (!self.admitsHolderPrio(t, id, holder_filter, prio)) continue;
            const held: []Ulid = if (flt.unheld or !(json or counting)) try self.store.heldArcsOf(self.gpa, id, if_done.items) else &.{};
            defer self.gpa.free(held);
            // Last of the filters, so the tail counts exactly the rows this one dropped.
            if (flt.unheld and held.len != 0) {
                if (!json) try held_rows.add(self.gpa, held);
                continue;
            }
            if (counting) {
                shown += 1;
                if (tally) |*ty| try ty.addLive(self, t, id);
                continue;
            }
            switch (page.take(shown)) {
                .skip => continue,
                // A full page still scans on, to count what --unheld withheld.
                .stop => if (flt.unheld and !json) continue else break,
                .emit => {},
            }
            const snips = try buildSnips(self.gpa, t.title, t.body, t.tags.items, words.items, search);
            defer freeSnips(self.gpa, snips);
            if (json) {
                if (shown != 0) try self.write(",");
                try self.appendRowSel(id, arc_id, with_body, if (search.snippet != null) snips else null, fields.items);
            } else {
                try self.printTaskLine(id, arc_id, held);
                if (held.len != 0) try held_rows.add(self.gpa, held);
                try self.printSnips(snips);
            }
            shown += 1;
        }
        if (count) {
            // stdout is the bare number, always. The withheld note still has to
            // be said somewhere (CLAUDE.md): stderr in plain-text mode. Under
            // --json (which is also every MCP call, whose result would carry
            // the warn buffer as a second block) it is dropped.
            if (!json) try self.withheldByDecisionsNote(.warn, opts);
            if (!json) try self.heldRowsNote(.warn, &held_rows, flt.unheld);
            return self.writeCount(shown);
        }
        if (tally) |*ty| {
            if (!json) try self.withheldByDecisionsNote(.warn, opts);
            if (!json) try self.heldRowsNote(.warn, &held_rows, flt.unheld);
            return self.writeTally(ty, json);
        }
        if (json) {
            // No footer and no rows: an array has nowhere to put a tail, and
            // adding decision rows would contradict the exclusion that just
            // kept them out. A machine reader asks `list --decision --state
            // open` instead — said in `next --help`, not left to be discovered.
            try self.write("]\n");
            return;
        }
        if (shown == 0) try self.write("(nothing ready)\n");
        try self.withheldByDecisionsNote(.stdout, opts);
        try self.heldRowsNote(.stdout, &held_rows, flt.unheld);
    }

    /// `--view <name>` named no configured view: say which exist.
    fn unknownView(self: *Cli, name: []const u8) Error {
        for (self.store.config.views_ignored) |bad| {
            const mine = std.mem.startsWith(u8, bad, "views.") and std.mem.eql(u8, bad["views.".len..], name);
            if (mine or std.mem.eql(u8, bad, "views")) {
                try self.print("trk: view '{s}' is malformed in {s}/{s} (see the load warning); fix it with `trk config set`\n", .{ name, tracker.store.tracker_subdir, tracker.store.config_name });
                return error.UsageError;
            }
        }
        try self.print("trk: unknown view '{s}' (", .{name});
        if (self.store.config.views.len == 0) {
            try self.write("none configured; define one with `trk config set views.<name>.not_tags '[\"tag\"]'`");
        } else {
            try self.write("configured: ");
            for (self.store.config.views, 0..) |v, k| {
                if (k != 0) try self.write(", ");
                try self.write(v.name);
            }
        }
        try self.write(")\n");
        return error.UsageError;
    }

    /// Say what `next` withheld because it is waiting on an unruled fork
    /// (01M2VFV84).
    ///
    /// Without this, excluding decisions from the frontier is a REGRESSION
    /// dressed as a fix: a decision that blocks work makes `next` print
    /// `(nothing ready)` with nothing explaining why, where the old
    /// `--not-tag <tag>` convention was at least opt-in and left the fork
    /// visible in a bare `next`.
    ///
    /// The `list --arc` compacted-members tail (01M2V2TSA) declined to give
    /// `next` a tail of its own, on the grounds that a graduated member is never
    /// an answer to "what can I work on". That reasoning does not reach here: a
    /// PENDING DECISION is precisely the answer to "why is nothing ready".
    /// The tail's text, written to `dst`: stdout for plain `next`, the stderr
    /// warn buffer for `next --count` (whose stdout is the bare number).
    fn withheldByDecisionsNote(self: *Cli, dst_kind: enum { stdout, warn }, opts: Store.NextOpts) Error!void {
        var n_decisions: usize = 0;
        const withheld = try self.store.blockedOnDecisionsWith(self.gpa, &n_decisions, opts);
        defer self.gpa.free(withheld);
        if (withheld.len == 0) return;
        const to_err = dst_kind == .warn;
        const dst = if (to_err) self.warn else self.out;
        try dst.print(
            self.gpa,
            "{s}{d} task(s) withheld: waiting on {d} pending decision(s).\n" ++
                "  `trk list --decision --state open` to see them; `trk rule <id> \"<the ruling>\"` releases the work.\n",
            .{ if (to_err) "trk: warning: " else "\n  ", withheld.len, n_decisions },
        );
    }

    /// Rows in held arcs, for `next`'s tail: how many rows, and per held arc how
    /// many of them (a row in two held arcs counts under both).
    const HeldRows = struct {
        rows: usize = 0,
        per_arc: std.AutoArrayHashMapUnmanaged([ulid.len]u8, usize) = .empty,

        fn deinit(h: *HeldRows, gpa: std.mem.Allocator) void {
            h.per_arc.deinit(gpa);
        }

        fn add(h: *HeldRows, gpa: std.mem.Allocator, arcs: []const Ulid) !void {
            h.rows += 1;
            for (arcs) |a| {
                const gop = try h.per_arc.getOrPut(gpa, a.text);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
        }
    };

    /// `next`'s held-arc tail (design.md "Held arcs"): which listed rows someone
    /// else hands out, or under `--unheld` what the filter withheld. An
    /// exclusion that says nothing is a silent hole.
    fn heldRowsNote(self: *Cli, dst_kind: enum { stdout, warn }, h: *HeldRows, withheld: bool) Error!void {
        if (h.rows == 0) return;
        const Ctx = struct {
            store: *Store,
            arcs: []const [ulid.len]u8,
            pub fn lessThan(c: @This(), a: usize, b: usize) bool {
                const x: Ulid = .{ .text = c.arcs[a] };
                const y: Ulid = .{ .text = c.arcs[b] };
                return switch (std.mem.order(u8, c.store.arcHolder(x).?, c.store.arcHolder(y).?)) {
                    .lt => true,
                    .gt => false,
                    .eq => Ulid.lessThan({}, x, y),
                };
            }
        };
        h.per_arc.sortUnstable(Ctx{ .store = self.store, .arcs = h.per_arc.keys() });
        const to_err = dst_kind == .warn;
        const dst = if (to_err) self.warn else self.out;
        try dst.print(self.gpa, "{s}{d} ready task(s) {s}: ", .{
            if (to_err) "trk: warning: " else "\n  ",
            h.rows,
            if (withheld) "withheld by --unheld, in held arcs" else "are in held arcs",
        });
        for (h.per_arc.keys(), h.per_arc.values(), 0..) |k, n, i| {
            const arc: Ulid = .{ .text = k };
            var sb: [ulid.len]u8 = undefined;
            try dst.print(self.gpa, "{s}{s} ({s}) x{d}", .{ if (i == 0) "" else ", ", self.store.arcHolder(arc).?, try self.shortId(arc, &sb), n });
        }
        try dst.append(self.gpa, '\n');
    }

    /// `  held: <holder>[,<holder>...]` for a text row in the held arcs `arcs`:
    /// distinct holders, sorted. Nothing when there are none.
    fn printHeldMark(self: *Cli, arcs: []const Ulid) !void {
        if (arcs.len == 0) return;
        const hs = try self.gpa.alloc([]const u8, arcs.len);
        defer self.gpa.free(hs);
        for (arcs, hs) |a, *h| h.* = self.store.arcHolder(a).?;
        std.sort.pdq([]const u8, hs, {}, Store.lessThanStr);
        for (hs, 0..) |h, i| {
            if (i != 0 and std.mem.eql(u8, h, hs[i - 1])) continue;
            try self.print("{s}{s}", .{ if (i == 0) "  held: " else ",", h });
        }
    }

    /// The one marker entry point (`stateMarker` is the pure state-to-mark helper): a DECISION gets `[?]` (01M2VFV84).
    ///
    /// `membersOf` closes over `needs`, so a decision filed `--blocks T` joins
    /// T's arc by reachability and lands in `render`'s TODO.md and in `tree`
    /// under T. Without a distinct marker it renders as an ordinary `[ ]`
    /// bullet — a question indistinguishable from a slice, in the projection
    /// whose entire contract is not-yet-built WORK. `[?]` only while it is still
    /// open: a ruled decision is `done` and reads `[x]` like anything else, so
    /// the marker tracks "awaiting a call", not the declaration.
    pub fn markerFor(self: *Cli, id: Ulid, st: State) []const u8 {
        if (st == .open and self.store.isDecision(id)) return "[?]";
        return stateMarker(st);
    }

    /// The effective rank of `id` for the verb in flight; with no `eff` set,
    /// the task's own rank and no lift.
    fn effOf(self: *Cli, id: Ulid) Store.Effective {
        if (self.eff) |*e| return e.get(id);
        return .{ .rank = model.rankOf(self.store.get(id).?.priority) };
    }

    /// The rank column of a `next`/`list` row: the EFFECTIVE rank number,
    /// suffixed `^` when a stronger waiter lifted it (`trk show` names the
    /// lifter), and the literal `unset` when the stored rank is unset and
    /// nothing lifts it — never a bare 0, never an unset task passed off as 100.
    fn rankText(self: *Cli, id: Ulid, buf: []u8) ![]const u8 {
        const e = self.effOf(id);
        if (e.lifted_by != null) return std.mem.print(buf, "{d}^", .{e.rank});
        const t = self.store.get(id).?;
        if (t.priority == 0) return "unset";
        return std.mem.print(buf, "{d}", .{e.rank});
    }

    /// `<short-id>  [<arc-seq>/<rank>]  <title>` — the `next` one-liner.
    /// `arc_id` (if given) selects which arc's seq to show; otherwise the best.
    /// The seq column prints `-` when the task has no `in` edge; the rank column
    /// is `rankText`. `held` is the held arcs the row is marked with.
    fn printTaskLine(self: *Cli, id: Ulid, arc_id: ?Ulid, held: []const Ulid) !void {
        const t = self.store.get(id).?;
        const seq = try self.seqFor(id, arc_id);
        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);
        var seq_buf: [16]u8 = undefined;
        var pri_buf: [16]u8 = undefined;
        const seq_txt = if (seq) |s| try std.mem.print(&seq_buf, "{d}", .{s}) else "-";
        try self.print("{s}  [{s}/{s}]  {s}", .{ sid, seq_txt, try self.rankText(id, &pri_buf), t.title });
        try self.printHeldMark(held);
        try self.write("\n");
    }

    /// The arc-seq to display for a task: if `arc_id` is given, that arc's seq;
    /// else the best (lowest) seq across all arcs the task carries an `in` for.
    fn seqFor(self: *Cli, id: Ulid, arc_id: ?Ulid) !?i32 {
        if (arc_id) |a| return try self.store.arcSeq(id, a);
        var best: ?i32 = null;
        for (try self.store.insOfTask(id)) |e| {
            if (best == null or e.seq < best.?) best = e.seq;
        }
        return best;
    }

    // ----------------------------------------------------------- list

    fn cmdList(self: *Cli, args: []const []const u8) Error!void {
        // The shared filter vocabulary is `Filters` (see `cmdNext`).
        var flt: Filters = .{};
        defer flt.deinit(self.gpa);
        var no_arc = false;
        // `--decision`: the pre-dispatch sweep — "what is still waiting on a
        // call" (01M2VFV83). This is the query the whole decisions mechanism
        // serves, and what replaces `list --tag scott-decision`. Combines with
        // `--state open` for the PENDING ones specifically: a declaration is
        // nature and stays true after a ruling, so `--decision` alone is every
        // decision ever raised, ruled or not.
        var decisions_only = false;
        // `--all`: include completed states (done/dropped/archived) that the
        // default hides. The escape hatch for the one-listing-of-everything
        // case, so nothing becomes unreachable.
        var show_all = false;
        var state_filter: ?State = null;
        var tag_filter: ?[]const u8 = null;
        var stale_days: ?usize = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (try self.parseFilter(&flt, args, &i)) {
                // a shared filter flag
            } else if (std.mem.eql(u8, args[i], "--stale")) {
                stale_days = try self.parseUsize(try self.flagVal(args, &i, "--stale"));
            } else if (std.mem.eql(u8, args[i], "--no-arc")) {
                no_arc = true;
            } else if (std.mem.eql(u8, args[i], "--decision")) {
                decisions_only = true;
            } else if (std.mem.eql(u8, args[i], "--all")) {
                show_all = true;
            } else if (std.mem.eql(u8, args[i], "--state")) {
                const sv = try self.flagVal(args, &i, "--state");
                state_filter = State.fromString(sv) orelse {
                    try self.print("trk: '{s}' is not a state\n", .{sv});
                    return error.BadState;
                };
            } else if (std.mem.eql(u8, args[i], "--tag")) {
                tag_filter = try self.flagVal(args, &i, "--tag");
            } else if (std.mem.startsWith(u8, args[i], "--")) {
                return self.unknownFlag(args[i]);
            } else {
                // Bare positional = a search term (shorthand for `--word`).
                try flt.words.append(self.gpa, args[i]);
            }
        }
        const arc_filter = flt.arc_filter;
        const limit = flt.limit;
        const json = flt.json;
        const words = &flt.words;
        const not_tags = &flt.not_tags;
        const not_words = &flt.not_words;
        const offset = flt.offset;
        const with_body = flt.with_body;
        const kinds = flt.kinds;
        const count = flt.count;
        const fields = &flt.fields;
        const holder_filter = flt.holder_filter;
        const prio = flt.prio;
        const count_by = flt.count_by;
        const search = flt.search;
        if (arc_filter != null and no_arc) {
            try self.write("trk: --arc and --no-arc are mutually exclusive\n");
            return error.UsageError;
        }
        if (stale_days != null and !decisions_only) {
            try self.write("trk: --stale applies to decisions: use `trk list --decision --stale <days>`\n");
            return error.UsageError;
        }
        const stale_cutoff: i64 = if (stale_days) |d|
            Io.Timestamp.now(self.io, .real).toMilliseconds() - @as(i64, @intCast(@min(d, 1 << 30))) * std.time.ms_per_day
        else
            0;
        try self.checkFilters(&flt);
        const arc_id: ?Ulid = if (arc_filter) |a| try self.resolve(a) else null;
        var members: ?[]Ulid = null;
        defer if (members) |m| self.gpa.free(m);
        if (arc_id) |a| {
            members = try self.store.membersOf(self.gpa, a);
        } else if (no_arc) {
            members = try self.store.arcless(self.gpa);
        }

        // Deterministic: iterate sorted ids (in-memory query over the fold).
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);
        // Rows come back ordered by EFFECTIVE rank, ULID order within a rank
        // (the sort is stable over the ULID-sorted ids), so an all-unset store
        // lists exactly as it always did.
        self.eff = try self.store.effectiveRanks(self.gpa);
        defer {
            self.eff.?.deinit(self.gpa);
            self.eff = null;
        }
        std.mem.sort(Ulid, ids, &self.eff.?, struct {
            fn lt(e: *const Store.EffectiveRanks, x: Ulid, y: Ulid) bool {
                return e.get(x).rank < e.get(y).rank;
            }
        }.lt);

        var tomb_filter: TombFilter = .{
            .state = state_filter,
            .show_all = show_all,
            .decisions_only = decisions_only,
            .tag = tag_filter,
            .words = words.items,
            .not_words = not_words.items,
            .kinds = kinds,
            .search = search,
            .unheld = if (flt.unheld) self.store else null,
            .no_rank_fields = holder_filter != null or prio != .none,
        };

        // Compacted rows: an arc's graduated members under `--arc`; otherwise
        // only through a SELECTIVE filter: `--decision` (every compacted
        // decision, 01M6RFY2E) or a positive search term (01M6RFY2C). `list`
        // and `list --all` alone never report compacted work outside an arc.
        var gone_buf: std.ArrayList(*const tracker.store.Tombstone) = .empty;
        defer gone_buf.deinit(self.gpa);
        if (arc_id) |a| {
            const g = try self.store.compactedMembers(self.gpa, a);
            defer self.gpa.free(g);
            try gone_buf.appendSlice(self.gpa, g);
        } else if (decisions_only) {
            for (self.store.tombstones.items) |*tb| {
                if (no_arc and tb.arcs.len != 0) continue;
                try gone_buf.append(self.gpa, tb);
            }
        } else if (words.items.len != 0 and compactedInScope(state_filter, show_all)) {
            // A positive search under --all (or --state archived|dropped) reaches
            // compacted rows too (01M6RFY2C): title always, body when scoped.
            for (self.store.tombstones.items) |*tb| {
                if (no_arc and tb.arcs.len != 0) continue;
                try gone_buf.append(self.gpa, tb);
            }
        }

        // A stale decision is OPEN; every compacted row is completed work.
        if (stale_days != null) gone_buf.clearRetainingCapacity();

        // Compacted BODIES are read only now, on demand, and only when a search
        // could use them: terms given, body in scope, compacted rows in scope
        // and some row to test. `Store.load` never reads the file (01M3YMBZP).
        var bodies: std.AutoHashMapUnmanaged([ulid.len]u8, []u8) = .empty;
        defer Store.freeTombstoneBodies(self.gpa, &bodies);
        if ((words.items.len != 0 or not_words.items.len != 0) and search.body and
            gone_buf.items.len != 0 and compactedInScope(state_filter, show_all))
        {
            // Only candidates that pass every filter but the term match, and the
            // file is not opened at all when none does.
            var wanted: std.ArrayList(Ulid) = .empty;
            defer wanted.deinit(self.gpa);
            for (gone_buf.items) |tb| {
                if (tomb_filter.admitsBase(tb)) try wanted.append(self.gpa, tb.id);
            }
            if (wanted.items.len != 0) {
                bodies = try self.store.tombstoneBodies(self.gpa, wanted.items);
                tomb_filter.bodies = &bodies;
            }
        }

        if (json and !count and count_by == null) try self.write("[");
        var tally: ?Tally = if (count_by) |k| Tally.init(self.gpa, k) else null;
        defer if (tally) |*ty| ty.deinit();
        var shown: usize = 0;
        var page: Page = .{ .offset = offset, .limit = limit };
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (state_filter) |sf| {
                if (t.state != sf) continue;
            } else if (!show_all and !isRemaining(t.state)) {
                // COMPLETED work is hidden unless asked for (01M2VPC6K). This is
                // the rule `archived` already followed — "retired to the
                // changelog; hidden unless asked for explicitly so the live list
                // stays clean" — applied one state earlier, where the same
                // reasoning holds and the numbers are worse: measured on trk's
                // own store the default listing was 29 completed rows out of 31,
                // i.e. 94% of it was noise, while `next` and the TODO.md
                // projection were clean because they already filter to remaining
                // work.
                //
                // It matters more now that decisions are nodes: a ruled decision
                // sits `done` until an archive run graduates it, and rulings
                // arrive steadily, so without this the default listing trends
                // toward being mostly answered questions.
                //
                // `--state done` is the archive queue (and the natural
                // pre-archive check), `--state archived` the graduated set, and
                // `--all` the union for when everything really is wanted.
                continue;
            }
            if (members) |m| if (!containsId(m, id)) continue;
            if (decisions_only and !self.store.isDecision(id)) continue;
            if (stale_days != null and !try self.store.decisionStale(self.gpa, id, stale_cutoff)) continue;
            if (tag_filter) |tf| if (!hasTag(t, tf)) continue;
            if (hasAnyTag(t, not_tags.items)) continue;
            if (!allWordsMatch(t, words.items, search)) continue;
            if (anyWordMatches(t, not_words.items, search)) continue;
            if (!kinds.admits(self.store, id)) continue;
            if (!self.admitsHolderPrio(t, id, holder_filter, prio)) continue;
            if (flt.unheld) {
                const held = try self.store.heldArcsOf(self.gpa, id, &.{});
                defer self.gpa.free(held);
                if (held.len != 0) continue;
            }
            if (count or count_by != null) {
                shown += 1;
                if (tally) |*ty| try ty.addLive(self, t, id);
                continue;
            }
            switch (page.take(shown)) {
                .skip => continue,
                .stop => break,
                .emit => {},
            }
            const snips = try buildSnips(self.gpa, t.title, t.body, t.tags.items, words.items, search);
            defer freeSnips(self.gpa, snips);
            if (json) {
                if (shown != 0) try self.write(",");
                try self.appendRowSel(id, arc_id, with_body, if (search.snippet != null) snips else null, fields.items);
            } else {
                try self.printListLine(id);
                try self.printSnips(snips);
            }
            shown += 1;
        }
        if (count) {
            // The count is the length of the `--json` listing: live rows plus
            // the compacted rows that listing would carry.
            for (gone_buf.items) |tb| {
                if (tomb_filter.admits(tb)) shown += 1;
            }
            return self.writeCount(shown);
        }
        if (tally) |*ty| {
            // Same rows as --count: live rows, then the compacted rows --json lists.
            for (gone_buf.items) |tb| {
                if (tomb_filter.admits(tb)) try ty.addTomb(self, tb);
            }
            return self.writeTally(ty, json);
        }
        if (json) {
            // The machine half of the footer below. Rows, not a sibling key:
            // `list --json` is an ARRAY by contract and a footer has nowhere to
            // live in one, so the choice is rows or nothing — and nothing leaves
            // the agent-facing half of this view carrying the exact defect the
            // human half just stopped carrying. Each row carries
            // `"compacted": true`, the key `show --json` already uses and that
            // design.md rules a machine reader should branch on, so a consumer
            // that wants today's output filters on one key rather than parsing
            // for an absence.
            //
            // They pass the SAME filters as the live rows (01M31H1JA). Appended
            // unfiltered, `--arc X --state open` answered 45 rows of which 33
            // were closed-and-GC'd work with no state at all — and under
            // `--decision` they read as unanswered questions. `--arc` narrows;
            // it must never widen what the other flags excluded.
            for (gone_buf.items) |tb| {
                if (!tomb_filter.admits(tb)) continue;
                switch (page.take(shown)) {
                    .skip => continue,
                    .stop => break,
                    .emit => {},
                }
                if (shown != 0) try self.write(",");
                const row_mark = self.out.items.len;
                try self.tombstoneJsonOpen(tb);
                if (search.snippet != null) {
                    const snips = try buildSnips(self.gpa, tb.title, tomb_filter.bodyOf(tb), &.{}, words.items, search);
                    defer freeSnips(self.gpa, snips);
                    try self.writeSnipsJson(snips);
                }
                try self.write("}");
                if (fields.items.len != 0) try self.projectRow(row_mark, fields.items, null);
                shown += 1;
            }
            try self.write("]\n");
            return;
        }
        // Outside `--arc` there is no footer to point at `tree`, so the
        // compacted decisions print as rows.
        if (arc_id == null) {
            for (gone_buf.items) |tb| {
                if (!tomb_filter.admits(tb)) continue;
                switch (page.take(shown)) {
                    .skip => continue,
                    .stop => break,
                    .emit => {},
                }
                try self.print("[x] compacted: {s}  {s}", .{ tb.short orelse &tb.id.text, tb.title });
                if (tb.ruled_by) |by| try self.print("  (ruled by {s})", .{by});
                try self.write("\n");
                const snips = try buildSnips(self.gpa, tb.title, tomb_filter.bodyOf(tb), &.{}, words.items, search);
                defer freeSnips(self.gpa, snips);
                try self.printSnips(snips);
                shown += 1;
            }
        }
        if (shown == 0) try self.write("(no matching tasks)\n");
        try self.compactedMemberFooter(arc_id, tomb_filter);
    }

    /// Can any compacted row pass the state gate? Every tombstone is completed
    /// work: shown by `--all`, or by `--state archived|dropped` (the only end
    /// states a tombstone carries that a state filter can name).
    fn compactedInScope(state_filter: ?State, show_all: bool) bool {
        if (state_filter) |sf| return sf == .archived or sf == .dropped;
        return show_all;
    }

    /// Whether a compacted arc member passes `list`'s filters (01M31H1JA).
    /// A tombstone keeps id, short, title, end state and decision nature
    /// (01M8NRG4R) — never tags; its body lives off the load path, in
    /// `tombstone-bodies.jsonl`, read only for a term search — so the rule is: admit only what the
    /// record can SHOW it satisfies. Its end state is `reason`; `ghost`/`unknown`
    /// match no state. A filter over a field it does not keep (`--tag`) drops
    /// it, and `--decision` admits only a record flagged `decision`, and search terms match its title and, when `bodies` was read (01M6RFY2C), its stored body.
    /// `--not-tag` can never exclude it: it carries no tag to exclude.
    /// `--not-word` is matched the same way as search terms.
    const TombFilter = struct {
        state: ?State,
        show_all: bool,
        decisions_only: bool,
        tag: ?[]const u8,
        words: []const []const u8,
        not_words: []const []const u8,
        kinds: KindSet = .{},
        search: Search = .{},
        /// `--holder` / `--priority` given: a tombstone keeps neither a lease
        /// nor a rank, so it can show it satisfies neither and is dropped.
        no_rank_fields: bool = false,
        /// `--unheld` given: the store that says which of the arcs on a
        /// tombstone are held.
        unheld: ?*Store = null,
        /// Compacted bodies, read on demand (see `cmdList`); null = not read.
        bodies: ?*const std.AutoHashMapUnmanaged([ulid.len]u8, []u8) = null,

        fn bodyOf(f: TombFilter, tb: *const tracker.store.Tombstone) ?[]const u8 {
            const m = f.bodies orelse return null;
            return m.get(tb.id.text);
        }

        /// Everything but the term match: state, kind, tag, decision, hold. What a row
        /// must pass before its body is worth reading.
        fn admitsBase(f: TombFilter, tb: *const tracker.store.Tombstone) bool {
            if (!f.kinds.admitsTomb(tb.isDecision())) return false;
            if (f.state) |sf| {
                if (!tb.reason.is(sf)) return false;
            } else if (!f.show_all) {
                // Every tombstone is completed work, which the default hides.
                return false;
            }
            if (f.tag != null or f.no_rank_fields) return false;
            if (f.decisions_only and !tb.isDecision()) return false;
            if (f.unheld) |st| for (tb.arcs) |a| if (st.arcHolder(a) != null) return false;
            return true;
        }

        fn admits(f: TombFilter, tb: *const tracker.store.Tombstone) bool {
            if (!f.admitsBase(tb)) return false;
            const body = f.bodyOf(tb);
            if (!tombAllWordsMatch(tb.title, body, f.words, f.search)) return false;
            if (tombAnyWordMatches(tb.title, body, f.not_words, f.search)) return false;
            return true;
        }
    };

    /// `list --arc <id>`'s graduated tail (01M2V2TSA).
    ///
    /// `list` is the one member-enumerating view where this is a
    /// self-inconsistency rather than an extension: it ALREADY lists closed work
    /// — `done` and `submitted` rows are ordinary output — and a compacted
    /// member is the only kind it silently drops, because `compact` deletes the
    /// `in` edge along with the member it collected (`serializeState`'s
    /// `gc_set`; an edge naming a collected id would re-materialize it as a
    /// ghost). So an arc that was fully built and graduated reads identically to
    /// one nobody ever sliced.
    ///
    /// A COUNT plus a pointer, not the rows themselves: `trk tree <arc>` already
    /// renders the full graduated block in a shape that cannot be skim-read as
    /// live work, and duplicating it here would be a second copy to keep in
    /// step. `next` and `docs/TODO.md` deliberately get nothing — `next` is a
    /// ready frontier that already omits done/blocked/leased members without
    /// anyone calling that a silent absence, and the projection's own contract
    /// is "only not-yet-built work" (Scott's call, 2026-09-18).
    ///
    /// Counts only the members the listing's filters admit (`TombFilter`,
    /// 01M31H1JA): the footer is the human half of the `--json` rows, and the
    /// two halves answer one question.
    fn compactedMemberFooter(self: *Cli, arc_id: ?Ulid, filter: TombFilter) Error!void {
        const a = arc_id orelse return;
        const gone = try self.store.compactedMembers(self.gpa, a);
        defer self.gpa.free(gone);
        var n: usize = 0;
        for (gone) |tb| {
            if (filter.admits(tb)) n += 1;
        }
        if (n == 0) return;
        var sb: [ulid.len]u8 = undefined;
        try self.print(
            "\n  +{d} compacted member(s) not shown — graduated out of the live store;\n" ++
                "  `trk tree {s}` names them.\n",
            .{ n, try self.shortId(a, &sb) },
        );
    }

    /// list one-liner: `<state-marker> <short-id>  <title>  #tags`.
    fn printListLine(self: *Cli, id: Ulid) !void {
        const t = self.store.get(id).?;
        var sb: [ulid.len]u8 = undefined;
        var rb: [16]u8 = undefined;
        try self.print("{s} {s}  [{s}]  {s}", .{ self.markerFor(id, t.state), try self.shortId(id, &sb), try self.rankText(id, &rb), t.title });
        for (t.tags.items) |tg| try self.print("  #{s}", .{tg});
        if (t.holder) |h| {
            var tb: [32]u8 = undefined;
            try self.print("  (held by {s} since {s})", .{ h, fmtTs(t.lease_ts, &tb) });
        }
        const held = try self.store.heldArcsOf(self.gpa, id, &.{});
        defer self.gpa.free(held);
        try self.printHeldMark(held);
        try self.write("\n");
    }

    // ----------------------------------------------------------- render (markdown)

    fn cmdRender(self: *Cli, args: []const []const u8) Error!void {
        var out_path: ?[]const u8 = null;
        // --brief / --full win over config render.brief for this call.
        var brief = self.store.config.render_brief;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--out")) {
                out_path = try self.flagVal(args, &i, "--out");
            } else if (std.mem.eql(u8, args[i], "--brief")) {
                brief = true;
            } else if (std.mem.eql(u8, args[i], "--full")) {
                brief = false;
            } else {
                return self.unknownFlag(args[i]);
            }
        }

        var md: std.ArrayList(u8) = .empty;
        defer md.deinit(self.gpa);
        try self.renderMarkdown(&md, brief);

        // Precedence: explicit --out > config render.out > stdout.
        const effective = out_path orelse self.store.config.render_out;
        if (effective) |p| {
            try self.writeOutFile(p, md.items);
            try self.print("wrote {d} bytes to {s}\n", .{ md.items.len, p });
        } else {
            try self.write(md.items);
        }
    }

    /// Build the TODO.md-style markdown projection into `buf`. Deterministic:
    /// arcs ordered by their root task's (stored priority, id); tasks within an arc in
    /// `next`/seq order (then id); a trailing "Arc-less" section. Writer-
    /// parameterized (a buffer) so it's testable without disk. `brief` picks the
    /// outline form; the caller resolves it (flags over config), so no render
    /// state outlives the call that asked for it.
    pub fn renderMarkdown(self: *Cli, buf: *std.ArrayList(u8), brief: bool) Error!void {
        const gpa = self.gpa;
        try buf.print(gpa,
            \\# TODO — remaining work
            \\
            \\> Generated by `trk render` from the in-repo issue tracker (`.tracker/`). Do not edit by hand —
            \\> mutate via `trk add`/`dep`/`in`/`edit`/`state` and regenerate.
            \\
        , .{});
        if (brief) try buf.print(gpa, "> Brief form: a title and a one-line summary per arc and task; read a body with `trk show <id>`.\n", .{});
        try buf.print(gpa, "\n", .{});

        // Arc-less drift: surfaced every regeneration so it can't go unnoticed
        // for weeks (`trk list --no-arc` for the list itself).
        try buf.print(gpa, "> Arc-less drift: {d} remaining task(s) belong to no arc (`trk list --no-arc`).\n\n", .{
            try self.arclessRemainingCount(),
        });

        // Collect arcs = every id `isArc` is true for (declared, `in`-target, or
        // back-compat `arc:` tag). Sort by (root prio, id).
        const arcs = try self.collectArcs();
        defer gpa.free(arcs);

        // Track which tasks have been printed under some arc, to build Arc-less.
        var printed = std.AutoHashMapUnmanaged([ulid.len]u8, void){};
        defer printed.deinit(gpa);

        // Pre-count how many arc sections will list each task: a task shared by
        // several arcs is listed in full exactly once (anchored), and every
        // later listing links back to it instead of repeating the body. Arc
        // order is deterministic, so "first" is stable across renders.
        var listing_count = std.AutoHashMapUnmanaged([ulid.len]u8, u32){};
        defer listing_count.deinit(gpa);
        for (arcs) |arc| {
            const members = try self.store.membersOf(gpa, arc);
            defer gpa.free(members);
            for (members) |id| {
                if (!isRemaining(self.store.get(id).?.state)) continue;
                if (self.store.isArc(id)) continue;
                const gop = try listing_count.getOrPut(gpa, id.text);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
        }

        for (arcs) |arc| {
            const arc_t = self.store.get(arc).?;
            const members = try self.store.membersOf(gpa, arc);
            defer gpa.free(members);
            // A finished root (done/dropped/archived) with nothing pending under
            // it is out of the projection like any other finished node; with a
            // pending member the section stays so that work is not orphaned.
            if (!isRemaining(arc_t.state)) {
                var any_pending = false;
                for (members) |id| {
                    if (!id.eql(arc) and isRemaining(self.store.get(id).?.state)) any_pending = true;
                }
                if (!any_pending) continue;
            }
            try buf.print(gpa, "## ", .{});
            try escapeInline(gpa, buf, arc_t.title);
            var asb: [ulid.len]u8 = undefined;
            const arc_short = try self.shortId(arc, &asb);
            try buf.print(gpa, "  ({s})\n", .{arc_short});
            // The arc's OWN body — the goal's rationale, and the prose most
            // worth reading in the section it heads. It was dropped entirely
            // until 2026-08-26: an arc renders as a heading rather than a
            // bullet, so it never reached `renderTaskBullet`, the only place
            // that had ever printed a body. No list-item indent, since a `##`
            // section's prose is document-level.
            if (brief) {
                try self.renderBriefSummary(buf, arc_t.body, "");
                try buf.print(gpa, "\n", .{});
            } else {
                try self.renderBody(buf, arc_t.body, "");
                try buf.print(gpa, "\n", .{});
            }

            // Members ordered by (seq-in-this-arc, id) — direct `in` members
            // carry an explicit seq, a reachability-only member (a shared
            // prereq) sorts after them. Deterministic; see orderMembers.
            const ordered = try self.orderMembers(arc, members);
            defer gpa.free(ordered);

            // An arc with no renderable member left is a real, recurring shape
            // (2026-08-27, 01M0ZC286): work finished but the arc root never
            // closed, or a goal whose slices were never filed. Rendering a bare
            // `## title (id)` with nothing under it reads as "here is live work"
            // when there is none — so track whether anything actually printed
            // and, if not, say so explicitly instead of leaving a heading that
            // looks like an omission.
            var has_bullet = false;
            for (ordered) |id| {
                // TODO = only not-yet-built work: show open/blocked/claimed/submitted, never the
                // finished/abandoned states (done graduates to the CHANGELOG via
                // `trk archive`; dropped is won't-do; archived is already recorded).
                if (!isRemaining(self.store.get(id).?.state)) continue;
                // An arc is always represented by its own section header, never a
                // bullet — skip any arc root here (its own section, or another arc
                // that reaches it via a `needs` edge). Mark printed so it doesn't
                // fall into the Arc-less section.
                if (self.store.isArc(id)) {
                    try printed.put(gpa, id.text, {});
                    continue;
                }
                const listing: Listing = if (printed.contains(id.text))
                    .repeat
                else if ((listing_count.get(id.text) orelse 1) > 1)
                    .anchored
                else
                    .plain;
                try self.renderTaskBullet(buf, id, arc, listing, brief);
                try printed.put(gpa, id.text, {});
                has_bullet = true;
            }
            if (!has_bullet) {
                try buf.print(gpa, "*(no open members under this arc)*\n", .{});
            }
            try buf.print(gpa, "\n", .{});
        }

        // Arc-less: every task printed by no arc section.
        const ids = try self.store.allIds(gpa);
        defer gpa.free(ids);
        var any_arcless = false;
        for (ids) |id| {
            if (printed.contains(id.text)) continue;
            if (!isRemaining(self.store.get(id).?.state)) continue;
            // An arc (declared, `in`-target, or back-compat `arc:` tag — the
            // unified `isArc`) is always represented by its own section above,
            // even with zero members — never list it as a stray Arc-less bullet.
            // (Belt-and-suspenders: `printed` already covers this for every
            // remaining-state arc root reachable from `collectArcs`, since it is
            // always its own first member; this check is the explicit backstop.)
            if (self.store.isArc(id)) continue;
            if (!any_arcless) {
                try buf.print(gpa, "## Arc-less\n\n", .{});
                any_arcless = true;
            }
            try self.renderTaskBullet(buf, id, null, .plain, brief);
        }
        if (any_arcless) try buf.print(gpa, "\n", .{});
    }

    /// How a task appears in a render section. A task reachable from several
    /// arcs is listed everywhere it belongs, but its full detail (tags,
    /// doc-refs, body) appears exactly once: the first listing carries an HTML
    /// anchor (the full ULID — the only stable fragment target a markdown list
    /// item can have), and every repeat renders its short id as a link back.
    const Listing = enum { plain, anchored, repeat };

    /// One markdown bullet: `- [marker] <short-id> <title> #tags (doc#sec)`,
    /// followed by the body (if any) as a 2-space-indented block. The blank
    /// line before the block is load-bearing: without it, markdown lazy-
    /// continuation fuses the body's first line into the title paragraph.
    fn renderTaskBullet(self: *Cli, buf: *std.ArrayList(u8), id: Ulid, arc: ?Ulid, listing: Listing, brief: bool) Error!void {
        const gpa = self.gpa;
        const t = self.store.get(id).?;
        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);
        const checkbox = self.markerFor(id, t.state);
        const seq = try self.seqFor(id, arc);
        switch (listing) {
            .plain => try buf.print(gpa, "- {s} `{s}`", .{ checkbox, sid }),
            .anchored => try buf.print(gpa, "- {s} <a id=\"{s}\"></a>`{s}`", .{ checkbox, &id.text, sid }),
            .repeat => {
                // Link back to the anchored first listing; keep the title (and
                // this arc's seq) for scanability, skip the repeated detail.
                try buf.print(gpa, "- {s} [`{s}`](#{s})", .{ checkbox, sid, &id.text });
                // seq 0 is the default (no explicit ordering) — omit it rather
                // than render the ABSENCE of ordering as noise. A genuine
                // non-zero seq uses "(seq N)", never bare "[N]": in markdown a
                // bare `[N]` is reference-link syntax with no definition, so it
                // rendered as an empty/broken anchor.
                if (seq) |s| if (s != 0) try buf.print(gpa, " (seq {d})", .{s});
                try buf.print(gpa, " ", .{});
                try escapeInline(gpa, buf, t.title);
                try buf.print(gpa, "\n", .{});
                return;
            },
        }
        if (seq) |s| if (s != 0) try buf.print(gpa, " (seq {d})", .{s});
        try buf.print(gpa, " ", .{});
        try escapeInline(gpa, buf, t.title);
        try self.writeTagsAndDocrefs(gpa, buf, t);
        try buf.print(gpa, "\n", .{});

        if (brief) return self.renderBriefSummary(buf, t.body, "  ");
        try self.renderBody(buf, t.body, "  ");
    }

    /// Byte cap on the brief form's one-line summary.
    const brief_summary_max = 140;

    /// The body's first non-blank line, trimmed, capped at `max` bytes at a
    /// UTF-8 boundary (a word boundary when one is close). null for a body with
    /// no non-blank line. Shared by the `<summary>` teaser and the brief form.
    fn bodyTeaser(body: []const u8, max: usize) ?struct { text: []const u8, truncated: bool } {
        var first: []const u8 = "";
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len != 0) {
                first = trimmed;
                break;
            }
        }
        if (first.len == 0) return null;
        var cut = first.len;
        const truncated = cut > max;
        if (truncated) {
            cut = max;
            // Never split a code point: back off over continuation bytes.
            while (cut > 0 and (first[cut] & 0xC0) == 0x80) cut -= 1;
            // Prefer a word boundary when one is close, so the teaser doesn't
            // end mid-word; fall back to the hard cut.
            const floor = max * 3 / 4;
            if (std.mem.findScalarLast(u8, first[0..cut], ' ')) |sp| {
                if (sp >= floor) cut = sp;
            }
        }
        return .{ .text = first[0..cut], .truncated = truncated };
    }

    /// Where a backslash must go to stop `line` (trimmed, non-empty) opening a
    /// markdown block when it directly follows a paragraph line, or null when
    /// it opens none. Exact rather than any-leading-punctuation, so a summary
    /// starting `**Bold:**` or `` `code` `` still renders as inline markup.
    fn briefBlockMarker(line: []const u8) ?usize {
        const c = line[0];
        const lead = runLen(line, 0, c);
        const after: u8 = if (lead < line.len) line[lead] else ' ';
        const spaced = after == ' ' or after == '\t';
        switch (c) {
            '>', '|' => return 0,
            // ATX heading: 1-6 `#` then a space or the end.
            '#' => return if (lead <= 6 and spaced) 0 else null,
            // Bullet item; or a thematic break / setext underline (3+ of the
            // char, nothing else but spaces).
            '-', '+', '*', '_', '=' => {
                if ((c == '-' or c == '+' or c == '*') and lead == 1 and spaced) return 0;
                if (c == '=' or c == '-') {
                    if (std.mem.trimEnd(u8, line, " \t").len == lead) return 0;
                }
                if (c != '+' and c != '=' and thematicBreak(line, c)) return 0;
                return null;
            },
            // Fence: 3+ backticks (whose info string has no backtick) or tildes.
            '`' => return if (lead >= 3 and std.mem.findScalar(u8, line[lead..], '`') == null) 0 else null,
            '~' => return if (lead >= 3) 0 else null,
            // Ordered item: 1-9 digits, then `.` or `)`, then a space or the end.
            '0'...'9' => {
                var d: usize = 0;
                while (d < line.len and std.ascii.isDigit(line[d])) d += 1;
                if (d > 9 or d == line.len or (line[d] != '.' and line[d] != ')')) return null;
                if (d + 1 < line.len and line[d + 1] != ' ' and line[d + 1] != '\t') return null;
                return d;
            },
            else => return null,
        }
    }

    /// 3+ `c` with only spaces/tabs between them and nothing else on the line.
    fn thematicBreak(line: []const u8, c: u8) bool {
        var n: usize = 0;
        for (line) |ch| {
            if (ch == c) n += 1 else if (ch != ' ' and ch != '\t') return false;
        }
        return n >= 3;
    }

    /// Brief form: ONE summary line under a bullet or arc heading, from the
    /// body's first non-blank line; nothing for an empty body. A leading
    /// markdown block marker is backslash-escaped so a summary can never open a
    /// block of its own. The summary line directly follows the bullet (no blank
    /// line), so the set is every block start that can interrupt a paragraph,
    /// plus setext underlines: under an arc heading the line is document-level,
    /// and an unescaped ``` there fences off the rest of the file.
    fn renderBriefSummary(self: *Cli, buf: *std.ArrayList(u8), body: []const u8, indent: []const u8) Error!void {
        const gpa = self.gpa;
        const tz = bodyTeaser(body, brief_summary_max) orelse return;
        try buf.appendSlice(gpa, indent);
        var text = tz.text;
        // Escape at the marker's delimiter (after an ordered list's digits).
        if (briefBlockMarker(text)) |at| {
            try buf.appendSlice(gpa, text[0..at]);
            try buf.append(gpa, '\\');
            text = text[at..];
        }
        try escapeProse(gpa, buf, text);
        if (tz.truncated) try buf.appendSlice(gpa, "…");
        try buf.append(gpa, '\n');
    }

    /// Render a task-or-arc BODY beneath its heading/bullet. `indent` is the
    /// list-item continuation prefix ("  " under a bullet, "" under a `##`
    /// section heading, where the body is document-level prose and indenting it
    /// two spaces would be meaningless at best and a code block at worst).
    ///
    /// Factored out of `renderTaskBullet` (2026-08-26) because an ARC ROOT never
    /// went through that function at all: an arc renders as a `## title (id)`
    /// section and its own body was simply dropped. Measured at the time: 37 of
    /// 304 open tasks with a substantive body had that body appear NOWHERE in
    /// the projection, and the sampled ones were all arc roots — which are
    /// exactly the tasks whose body states a goal's rationale, so the omission
    /// hit the highest-value prose in the file.
    fn renderBody(self: *Cli, buf: *std.ArrayList(u8), body_raw: []const u8, indent: []const u8) Error!void {
        const gpa = self.gpa;
        const body = std.mem.trimEnd(u8, body_raw, "\n");
        if (body.len == 0) return;
        try buf.print(gpa, "\n", .{});
        // A body long enough to hide is wrapped in a `<details>` disclosure so
        // the projection reads as an outline of TITLES on GitHub (and any
        // HTML-rendering viewer), with the prose one click away. The raw bytes
        // are unchanged for the plain-text/agent reader — `cat TODO.md` still
        // shows every body in full, which is why the body is NOT dropped or
        // elided, only folded. A short single-line body is left inline: a
        // disclosure whose summary IS the whole body hides nothing.
        const collapse = !fitsInlineBody(body);
        if (collapse) {
            // On one line: `<details>` opens an HTML block that ends at the next
            // blank line, and the blank line after it is what puts the body back
            // into MARKDOWN parsing rather than raw HTML.
            try buf.print(gpa, "{s}<details><summary>", .{indent});
            try self.writeBodySummary(buf, body);
            try buf.print(gpa, "</summary>\n\n", .{});
        }
        try self.writeMarkdownBody(buf, body, indent);
        // Blank line before the close: `</details>` must start its own HTML
        // block, and it keeps the caller's indent so a bullet's disclosure stays
        // INSIDE the list item instead of terminating it.
        if (collapse) try buf.print(gpa, "\n{s}</details>\n", .{indent});
        try buf.print(gpa, "\n", .{});
    }

    /// Write a body as markdown lines under `indent`, neutralizing the two ways
    /// body text can break the DOCUMENT around it rather than just itself:
    ///
    /// - A heading-shaped line would hijack the projection's own `#`/`##`
    ///   hierarchy, so it gets a leading backslash. Bodies are informally
    ///   markdown by convention and that stays true for everything else — a
    ///   leading `-` bullet list still renders as a list.
    /// - A `<` opens raw HTML (01M3F4JTG): an Enix body quoting
    ///   `<a path clipd can reach ...>` became an `<a>` tag nothing closed, and
    ///   every later task in TODO.md rendered as one link. Prose `<` is written
    ///   `&lt;` (`escapeProse`), which also stops a body line from opening an
    ///   HTML block that would swallow the disclosure `renderBody` emits.
    ///
    /// Fenced code blocks pass through untouched: their content is literal, so
    /// either escape would show up as a stray `\` or `&lt;`. Escaping runs per
    /// PARAGRAPH, not per line, because a code span may cross a line break and
    /// its `<` is literal too. An indented code block is deliberately NOT
    /// detected: telling one from a list item's continuation needs the whole
    /// container structure, and the cost of guessing wrong is lopsided — a
    /// stray `&lt;` in code is cosmetic, a missed `<a` swallows the document.
    fn writeMarkdownBody(self: *Cli, buf: *std.ArrayList(u8), body: []const u8, indent: []const u8) Error!void {
        const gpa = self.gpa;
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(gpa);
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |line| try lines.append(gpa, line);
        var esc: std.ArrayList(u8) = .empty;
        defer esc.deinit(gpa);

        var fence: ?Fence = null;
        var i: usize = 0;
        while (i < lines.items.len) {
            const line = lines.items[i];
            if (fence) |f| {
                try writeBodyLine(gpa, buf, indent, line);
                if (f.closedBy(line)) fence = null;
                i += 1;
                continue;
            }
            if (isBlankLine(line)) {
                try writeBodyLine(gpa, buf, indent, line);
                i += 1;
                continue;
            }
            if (Fence.opens(line)) |f| {
                try writeBodyLine(gpa, buf, indent, line);
                fence = f;
                i += 1;
                continue;
            }
            // A paragraph runs to the next blank line or fence opener (a fence
            // may interrupt a paragraph); no code span can cross either.
            var j = i + 1;
            while (j < lines.items.len and !isBlankLine(lines.items[j]) and Fence.opens(lines.items[j]) == null) j += 1;
            const last = lines.items[j - 1];
            const start = @intFromPtr(line.ptr) - @intFromPtr(body.ptr);
            const end = @intFromPtr(last.ptr) - @intFromPtr(body.ptr) + last.len;
            esc.clearRetainingCapacity();
            try escapeProse(gpa, &esc, body[start..end]);
            var pit = std.mem.splitScalar(u8, esc.items, '\n');
            while (pit.next()) |pl| {
                try buf.print(gpa, "{s}", .{indent});
                // Leading whitespace is skipped before testing: CommonMark
                // allows up to 3 leading spaces on an ATX heading, and inside a
                // list item several MORE still parse as a heading rather than
                // an indented code block.
                const lead = leadingWhitespaceLen(pl);
                const rest = pl[lead..];
                if (isHeadingHazard(rest)) {
                    try buf.print(gpa, "{s}\\{s}\n", .{ pl[0..lead], rest });
                } else {
                    try buf.print(gpa, "{s}\n", .{pl});
                }
            }
            i = j;
        }
    }

    fn writeBodyLine(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), indent: []const u8, line: []const u8) Error!void {
        if (line.len == 0) return buf.print(gpa, "\n", .{});
        try buf.print(gpa, "{s}{s}\n", .{ indent, line });
    }

    fn isBlankLine(line: []const u8) bool {
        return std.mem.trim(u8, line, " \t\r").len == 0;
    }

    /// A fenced code block's opener: three or more backticks or tildes.
    const Fence = struct {
        ch: u8,
        len: usize,

        fn opens(line: []const u8) ?Fence {
            const rest = line[leadingWhitespaceLen(line)..];
            if (rest.len < 3 or (rest[0] != '`' and rest[0] != '~')) return null;
            const n = runLen(rest, 0, rest[0]);
            if (n < 3) return null;
            // A backtick fence's info string may not contain a backtick —
            // ```` ```x``` ```` on one line is a code SPAN, not a fence.
            if (rest[0] == '`' and std.mem.findScalar(u8, rest[n..], '`') != null) return null;
            return .{ .ch = rest[0], .len = n };
        }

        /// Closed by a run of the same character at least as long, alone on
        /// its line.
        fn closedBy(f: Fence, line: []const u8) bool {
            const rest = line[leadingWhitespaceLen(line)..];
            const n = runLen(rest, 0, f.ch);
            return n >= f.len and isBlankLine(rest[n..]);
        }
    };

    fn runLen(s: []const u8, from: usize, c: u8) usize {
        var k = from;
        while (k < s.len and s[k] == c) k += 1;
        return k - from;
    }

    /// `escapeProse` for text that must stay on ONE line (a title, tag, doc id,
    /// section or path in a bullet or heading): a CR or LF — refused at write,
    /// but legacy logs may hold one — becomes a space, so it can never end the
    /// bullet or heading early and start a block of its own.
    fn escapeInline(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
        var start: usize = 0;
        for (text, 0..) |c, i| {
            if (c != '\n' and c != '\r') continue;
            try escapeProse(gpa, out, text[start..i]);
            try out.append(gpa, ' ');
            start = i + 1;
        }
        try escapeProse(gpa, out, text[start..]);
    }

    /// ` #tag` and ` (doc#section)` suffixes of a bullet, escaped like titles:
    /// a tag `a<b` must not open raw HTML. The doc id is resolved through the
    /// registry to its path, falling back to the raw id so an unregistered one
    /// still renders.
    fn writeTagsAndDocrefs(self: *Cli, gpa: std.mem.Allocator, buf: *std.ArrayList(u8), t: Task) Error!void {
        for (t.tags.items) |tg| {
            try buf.appendSlice(gpa, " #");
            try escapeInline(gpa, buf, tg);
        }
        for (t.docrefs.items) |dr| {
            const display = self.store.docPath(dr.doc_id) orelse dr.doc_id;
            try buf.appendSlice(gpa, " (");
            try escapeInline(gpa, buf, display);
            if (dr.section_id) |sec| {
                try buf.append(gpa, '#');
                try escapeInline(gpa, buf, sec);
            }
            try buf.append(gpa, ')');
        }
    }

    /// Append `text` (inline markdown) to `out` with every `<` outside a code
    /// span written `&lt;`, so no body or title can open raw HTML in the
    /// projection (01M3F4JTG). A code span — a backtick run closed by a run of
    /// the SAME length — is copied verbatim, since its `<` is already literal
    /// and `&lt;` there would display as written. An unmatched run is literal
    /// backticks, so escaping continues past it. A backslash escape is copied
    /// as a pair: `\<` already renders a literal `<`, and `` \` `` is not a
    /// span opener. `&` is left alone; the worst it can do is display an
    /// entity a body spelled out, which breaks nothing around it.
    fn escapeProse(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == '\\' and i + 1 < text.len) {
                try out.appendSlice(gpa, text[i .. i + 2]);
                i += 2;
            } else if (c == '`') {
                const n = runLen(text, i, '`');
                const stop = if (findBacktickRun(text, i + n, n)) |close| close + n else i + n;
                try out.appendSlice(gpa, text[i..stop]);
                i = stop;
            } else {
                if (c == '<') try out.appendSlice(gpa, "&lt;") else try out.append(gpa, c);
                i += 1;
            }
        }
    }

    /// Start of the next backtick run of exactly `n` at or after `from`.
    fn findBacktickRun(text: []const u8, from: usize, n: usize) ?usize {
        var k = from;
        while (k < text.len) {
            if (text[k] != '`') {
                k += 1;
                continue;
            }
            const m = runLen(text, k, '`');
            if (m == n) return k;
            k += m;
        }
        return null;
    }

    /// Byte cap on the `<summary>` teaser. Long enough to carry a real sentence
    /// fragment, short enough that a collapsed task stays one line at a normal
    /// width.
    const summary_max = 72;

    /// True if a body should be printed inline rather than folded into a
    /// `<details>`: one line, and short enough that the teaser would have been
    /// the whole of it anyway.
    fn fitsInlineBody(body: []const u8) bool {
        return std.mem.findScalar(u8, body, '\n') == null and body.len <= summary_max;
    }

    /// The collapsed teaser: the body's first non-blank line, capped at
    /// `summary_max` bytes (backed off to a UTF-8 boundary, with an ellipsis
    /// when it was cut). `&` and `<` are entity-escaped — inside `<summary>`
    /// the text is HTML, not markdown, so an unescaped `<` in a body (a type
    /// parameter, a `<id>` placeholder, a stray tag) would be swallowed as
    /// markup and silently eat the rest of the teaser.
    fn writeBodySummary(self: *Cli, buf: *std.ArrayList(u8), body: []const u8) Error!void {
        const gpa = self.gpa;
        // A body of nothing but blank lines has no teaser to show; the bullet
        // still gets a disclosure, so give it a label rather than an empty one.
        const tz = bodyTeaser(body, summary_max) orelse {
            try buf.print(gpa, "body", .{});
            return;
        };
        for (tz.text) |ch| switch (ch) {
            '&' => try buf.print(gpa, "&amp;", .{}),
            '<' => try buf.print(gpa, "&lt;", .{}),
            else => try buf.append(gpa, ch),
        };
        if (tz.truncated) try buf.print(gpa, "…", .{});
    }

    /// Index of the first non-space/tab byte in `line` (== `line.len` if the
    /// line is all whitespace). Used to find where a hazard character sits so
    /// the escaping backslash can be inserted AT that point, not at column 0.
    fn leadingWhitespaceLen(line: []const u8) usize {
        var i: usize = 0;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
        return i;
    }

    /// True if `rest` (a line with leading whitespace already stripped) would
    /// be parsed as markdown heading structure, outranking the render's own
    /// `#`/`##` hierarchy: an ATX heading (`#`...`######` at line-start), or a
    /// setext underline (a line consisting of ONLY `=` or ONLY `-`
    /// characters, CommonMark also permits trailing whitespace on that line)
    /// — which, following a non-blank line, retroactively turns THAT line
    /// into an H1/H2. A setext-shaped line is flagged unconditionally (not
    /// only when a preceding line is known) since escaping it is harmless
    /// either way. List markers (`- item`, which always carry a space +
    /// content after the dash) and inline formatting are deliberately left
    /// alone.
    fn isHeadingHazard(rest: []const u8) bool {
        if (rest.len == 0) return false;
        if (rest[0] == '#') return true;
        const setext = std.mem.trimEnd(u8, rest, " \t");
        return setext.len != 0 and (isAllChar(setext, '=') or isAllChar(setext, '-'));
    }

    fn isAllChar(s: []const u8, c: u8) bool {
        for (s) |ch| {
            if (ch != c) return false;
        }
        return true;
    }

    // ----------------------------------------------------------- tree (ASCII)

    fn cmdTree(self: *Cli, args: []const []const u8) Error!void {
        var id_arg: ?[]const u8 = null;
        var json = false;
        var extra_positional = false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (id_arg == null) {
                id_arg = a;
            } else {
                extra_positional = true;
            }
        }
        if (extra_positional) {
            try self.write("trk: usage: trk tree [<arc-or-task-id>] [--json]\n");
            return error.UsageError;
        }
        const want = id_arg orelse return self.treeForest(json);
        // Same three-way verdict `show` gives (01M2M2K1J): live 0, COMPACTED 2,
        // absent 1. `tree` answering "no task matches" for an arc that was
        // built and graduated is the SAME misreading this task is about,
        // pointing at the root instead of at its members — so it gets the same
        // answer, and the arc's graduated members are listed under it.
        const mark = self.out.items.len;
        const root = self.resolve(want) catch |e| {
            if (e != error.NoSuchId) return e;
            switch (self.store.lookupTombstone(want)) {
                .none => return e,
                .ambiguous => |n| return self.ambiguousCompacted(mark, want, n, true),
                .one => |tb| {
                    self.out.shrinkRetainingCapacity(mark);
                    if (json) {
                        try self.tombstoneJsonOpen(tb);
                        try self.compactedMembersJson(tb.id);
                        try self.write("}\n");
                    } else {
                        try self.tombstoneRecord(tb);
                        try self.compactedMemberBlock(tb.id);
                        try self.tombstoneFooter(tb);
                    }
                    return error.CompactedId;
                },
            }
        };
        if (json) {
            var tc: TreeCtx = .{ .ccounts = try self.store.compactedCounts(self.gpa), .forest = false };
            defer tc.deinit(self.gpa);
            try self.treeJson(root, true, null, &tc);
            try self.write("\n");
            return;
        }
        try self.renderTree(root);
    }

    /// State threaded through one `tree --json` / forest walk.
    const TreeCtx = struct {
        /// Tasks already expanded in the CURRENT arc's expansion (forest mode:
        /// swapped fresh on entering each arc, so a task that is a prereq of
        /// another arc still expands, with its prereqs, under its own arc).
        visited: std.AutoHashMapUnmanaged([ulid.len]u8, void) = .empty,
        /// Forest only: arcs already expanded anywhere in the output; each
        /// arc expands exactly once, later mentions are `seen` references.
        arcs: std.AutoHashMapUnmanaged([ulid.len]u8, void) = .empty,
        /// Graduated-member count per arc (`Store.compactedCounts`), one pass.
        ccounts: std.AutoHashMapUnmanaged([ulid.len]u8, u32),
        /// Whole-forest walk: every arc node expands as an arc (members, then
        /// its own prereqs), and an arc reached only through a `needs` edge is
        /// a reference (`seen`), never expanded under the edge.
        forest: bool,
        /// Is `id` a repeat? An arc in forest mode: already expanded
        /// anywhere; anything else: already expanded in this arc's walk.
        fn repeat(self: *const TreeCtx, id: Ulid, is_arc: bool) bool {
            if (self.forest and is_arc) return self.arcs.contains(id.text);
            return self.visited.contains(id.text);
        }
        /// Begin expanding `id`; an arc in forest mode starts a fresh task
        /// scope, returned for `leave` to restore.
        fn enter(self: *TreeCtx, gpa: std.mem.Allocator, id: Ulid, as_arc: bool) std.mem.Allocator.Error!?std.AutoHashMapUnmanaged([ulid.len]u8, void) {
            if (self.forest and as_arc) {
                try self.arcs.put(gpa, id.text, {});
                const saved = self.visited;
                self.visited = .empty;
                try self.visited.put(gpa, id.text, {});
                return saved;
            }
            try self.visited.put(gpa, id.text, {});
            return null;
        }
        fn leave(self: *TreeCtx, gpa: std.mem.Allocator, saved: ?std.AutoHashMapUnmanaged([ulid.len]u8, void)) void {
            if (saved) |sv| {
                self.visited.deinit(gpa);
                self.visited = sv;
            }
        }
        fn deinit(self: *TreeCtx, gpa: std.mem.Allocator) void {
            self.visited.deinit(gpa);
            self.arcs.deinit(gpa);
            self.ccounts.deinit(gpa);
        }
    };

    /// One child of a tree node: `seq` is set iff it is a direct `in` member of
    /// the node's arc (`via:"in"`); otherwise it is a prereq (`via:"needs"`).
    const Kid = struct { id: Ulid, seq: ?i32 };

    /// Children of `id`. As an arc (`as_arc`): direct `in` members then its own
    /// prereqs, ordered by (seq in this arc, id), a task that is both a member
    /// and a prereq listed once as a member. Otherwise its prereqs by id.
    /// Caller frees.
    fn treeKids(self: *Cli, id: Ulid, as_arc: bool) Error![]Kid {
        const gpa = self.gpa;
        var ids: std.ArrayList(Ulid) = .empty;
        defer ids.deinit(gpa);
        var seqs = std.AutoHashMapUnmanaged([ulid.len]u8, i32){};
        defer seqs.deinit(gpa);
        if (as_arc) {
            var seen_child = std.AutoHashMapUnmanaged([ulid.len]u8, void){};
            defer seen_child.deinit(gpa);
            for (try self.store.insOfArc(id)) |e| {
                const gop = try seen_child.getOrPut(gpa, e.task.text);
                if (gop.found_existing) continue;
                try ids.append(gpa, e.task);
                try seqs.put(gpa, e.task.text, e.seq);
            }
            for (try self.store.needsFrom(id)) |e| {
                const gop = try seen_child.getOrPut(gpa, e.to.text);
                if (!gop.found_existing) try ids.append(gpa, e.to);
            }
            try sortByArcSeqThenId(self, id, ids.items);
        } else {
            for (try self.store.needsFrom(id)) |e| try ids.append(gpa, e.to);
            std.sort.pdq(Ulid, ids.items, {}, Ulid.lessThan);
        }
        const out = try gpa.alloc(Kid, ids.items.len);
        for (ids.items, out) |c, *k| k.* = .{ .id = c, .seq = seqs.get(c.text) };
        return out;
    }

    /// `,"arc":true,"standing":..,"drained":..,"progress":{..},"compacted_count":n,
    /// "parents":[..][,"holder":".."]` for an arc node; nothing for a plain task. The values
    /// are the store's own answers (`arcDrained`, `arcProgress`,
    /// `isStanding`, `arcParents`), never re-derived here.
    fn arcFactsJson(self: *Cli, id: Ulid, tc: *const TreeCtx) Error!void {
        if (!self.store.isArc(id)) return;
        const pr = try self.store.arcProgress(id);
        try self.print(",\"arc\":true,\"standing\":{s},\"drained\":{s},\"progress\":{{\"done\":{d},\"total\":{d}}},\"compacted_count\":{d},\"parents\":[", .{
            if (self.store.isStanding(id)) "true" else "false",
            if (try self.store.arcDrained(id)) "true" else "false",
            pr.done,
            pr.total,
            tc.ccounts.get(id.text) orelse 0,
        });
        const ps = try self.store.arcParents(self.gpa, id);
        defer self.gpa.free(ps);
        for (ps, 0..) |p, i| {
            if (i != 0) try self.write(",");
            try self.print("\"{s}\"", .{&p.text});
        }
        try self.write("]");
        try self.arcHolderJson(id);
    }

    /// Whole arc forest (`trk tree` with no id). Roots are the arcs no other
    /// arc holds by a direct `in` edge (needs-reachability never makes a child),
    /// in `collectArcs` order. A nested arc is a direct `in` member of its
    /// parent and expands under it. `in` nesting is not checked acyclic on load
    /// (a merge can forge a cycle), so an arc the walk from the roots never
    /// reached is in such a cycle or hangs off one: `cycleRepresentative`
    /// finds the cycle and roots it at its lowest member, the walk marks the
    /// back edge `seen`, and this repeats until every arc has been expanded.
    fn treeForest(self: *Cli, json: bool) Error!void {
        const gpa = self.gpa;
        var tc: TreeCtx = .{ .ccounts = try self.store.compactedCounts(gpa), .forest = true };
        defer tc.deinit(gpa);
        const arcs = try self.collectArcs();
        defer gpa.free(arcs);

        var roots: std.ArrayList(Ulid) = .empty;
        defer roots.deinit(gpa);
        for (arcs) |a| {
            const ps = try self.store.arcParents(gpa, a);
            defer gpa.free(ps);
            if (ps.len == 0) try roots.append(gpa, a);
        }

        if (json) try self.write("{\"roots\":[");
        var n: usize = 0;
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(gpa);
        for (roots.items) |r| {
            try self.forestRoot(r, json, n, &prefix, &tc);
            n += 1;
        }
        // Arcs the walk never reached are in an `in` cycle with no root, or
        // hang (transitively) off one. Walk up first parents from the first
        // such arc until an id repeats: that closes the cycle, and its lowest
        // member in `arcs` order is the root, so a descendant that outranks the
        // cycle never becomes the root over it.
        for (arcs) |a| {
            if (tc.arcs.contains(a.text)) continue;
            const rep = try self.cycleRepresentative(a, arcs);
            try self.forestRoot(rep, json, n, &prefix, &tc);
            n += 1;
        }
        if (json) try self.write("]}\n");
    }

    /// The arc to root a rootless `in` component at, given any unreached arc
    /// `start` in it (all of an unreached arc's parents are unreached too, or
    /// it would have been expanded from a visited parent). Follows the first
    /// parent until an id repeats, then returns the cycle member that comes
    /// first in `order`.
    fn cycleRepresentative(self: *Cli, start: Ulid, order: []const Ulid) Error!Ulid {
        const gpa = self.gpa;
        var path: std.ArrayList(Ulid) = .empty;
        defer path.deinit(gpa);
        var cur = start;
        while (true) {
            for (path.items, 0..) |q, i| {
                if (!q.eql(cur)) continue;
                var best = path.items[i];
                var best_pos: usize = std.math.maxInt(usize);
                for (path.items[i..]) |m| {
                    const pos = for (order, 0..) |o, k| {
                        if (o.eql(m)) break k;
                    } else continue;
                    if (pos < best_pos) {
                        best_pos = pos;
                        best = m;
                    }
                }
                return best;
            }
            try path.append(gpa, cur);
            const ps = try self.store.arcParents(gpa, cur);
            defer gpa.free(ps);
            if (ps.len == 0) return cur; // unreachable by the invariant; stay total
            cur = ps[0];
        }
    }

    fn forestRoot(self: *Cli, id: Ulid, json: bool, n: usize, prefix: *std.ArrayList(u8), tc: *TreeCtx) Error!void {
        if (json) {
            if (n != 0) try self.write(",");
            try self.treeJson(id, true, null, tc);
        } else {
            if (n != 0) try self.write("\n");
            try self.forestTextNode(prefix, id, null, true, true, tc);
        }
    }

    fn forestTextNode(self: *Cli, prefix: *std.ArrayList(u8), id: Ulid, kid: ?Kid, last: bool, is_root: bool, tc: *TreeCtx) Error!void {
        const gpa = self.gpa;
        const t = self.store.get(id).?;
        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);
        const connector: []const u8 = if (is_root) "" else if (last) "└─ " else "├─ ";
        try self.print("{s}{s}{s} {s} {s}", .{ prefix.items, connector, self.markerFor(id, t.state), sid, t.title });
        const is_arc = self.store.isArc(id);
        // The (done/total) suffix is the forest's; the single-root `tree <id>` text omits it.
        if (is_arc and tc.forest) {
            const pr = try self.store.arcProgress(id);
            try self.print("  ({d}/{d}", .{ pr.done, pr.total });
            if (self.store.isStanding(id)) try self.write(", standing");
            const cc = tc.ccounts.get(id.text) orelse 0;
            if (cc != 0) try self.print(", {d} compacted", .{cc});
            try self.write(")");
        }
        // Forest: an arc expands wherever it is a root or a direct member.
        // Single root (as `treeJson`): only the root expands as an arc; every
        // other node lists just its prereqs.
        const expand_arc = if (tc.forest) is_arc and (kid == null or kid.?.seq != null) else is_root;
        if ((tc.forest and is_arc and !expand_arc) or tc.repeat(id, is_arc)) {
            // A prereq edge to an arc not expanded yet points FORWARD.
            const fwd = tc.forest and is_arc and !expand_arc and !tc.repeat(id, is_arc);
            try self.write(if (fwd) " (\u{2193} below)\n" else " (\u{2191} seen)\n");
            return;
        }
        try self.write("\n");
        const saved = try tc.enter(gpa, id, expand_arc);
        defer tc.leave(gpa, saved);
        const kids = try self.treeKids(id, expand_arc);
        defer gpa.free(kids);
        const old_len = prefix.items.len;
        if (!is_root) try prefix.appendSlice(gpa, if (last) "   " else "\u{2502}  ");
        defer prefix.shrinkRetainingCapacity(old_len);
        for (kids, 0..) |k, i| try self.forestTextNode(prefix, k.id, k, i == kids.len - 1, false, tc);
    }

    /// ASCII prereq hierarchy rooted at `root`. If `root` is an arc (has direct
    /// `in` members), the arc's members nest under it as branches; each task's
    /// `needs`-prereqs nest recursively beneath it. DAG-safe via a visited set:
    /// a node reached a second time prints `(↑ seen)` instead of re-expanding,
    /// so a diamond/shared-prereq never loops. The same walk as the forest
    /// (`forestTextNode`), over a single-root, non-forest `TreeCtx`, exactly as
    /// `treeJson` does for `--json`.
    pub fn renderTree(self: *Cli, root: Ulid) Error!void {
        var tc: TreeCtx = .{ .ccounts = .empty, .forest = false };
        defer tc.deinit(self.gpa);
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(self.gpa);
        try self.forestTextNode(&prefix, root, null, true, true, &tc);
        try self.compactedMemberBlock(root);
    }

    /// The graduated half of an arc's membership: every member `trk compact`
    /// collected, recovered from the tombstone index (01M29P5T7).
    ///
    /// Emitted UNCONDITIONALLY when there is anything to emit, with no flag to
    /// turn it on. A `--archived` flag would leave the silence exactly where it
    /// hurt: the reader who was misled did not know to ask, because the empty
    /// tree gave him no reason to. Absence is only fixed by making it speak.
    ///
    /// Shaped so a graduated member CANNOT be skimmed as a live one, which is
    /// the same rule `showTombstone` follows: no `[x]`-style state marker, no
    /// box-drawing connector, every row prefixed `compacted:`, under a heading.
    /// And when the arc has no graduated members this writes NOTHING — a
    /// genuinely unsliced arc must still render as genuinely empty, or the fix
    /// has only moved the ambiguity.
    fn compactedMemberBlock(self: *Cli, arc: Ulid) Error!void {
        const gpa = self.gpa;
        const members = try self.store.compactedMembers(gpa, arc);
        defer gpa.free(members);
        if (members.len == 0) {
            // One state, and only one, where an empty block still cannot be
            // read (01M2V2TYC): a store with NO tombstone index at all. Then
            // "no compacted members" and "nothing has ever been recorded here"
            // are the same silence — which is the exact ambiguity this block
            // exists to end. Said once, only for an arc (a plain task's tree
            // has no membership question), and never when the index has
            // anything in it: after the rebuild learned to recover `in` edges,
            // a populated index with no hit for this arc is a real answer.
            if (self.store.tombstones.items.len == 0 and self.store.isArc(arc)) {
                try self.print("\n  (no tombstone index in this store — if it has ever run `trk compact`,\n" ++
                    "   run `trk tombstones --rebuild`: graduated members cannot be reported without it.)\n", .{});
            }
            return;
        }

        try self.print("\ncompacted members ({d}) — built, closed, and GC'd out of the live store:\n", .{members.len});
        for (members) |tb| {
            try self.print("  compacted: {s}  was {s}  {s}\n", .{
                tb.short orelse &tb.id.text,
                tb.reason.token(),
                if (tb.title.len != 0) tb.title else "(title not recorded)",
            });
        }
        try self.print("  These are NOT missing members: an arc whose live tree is empty has NOT been shown\n" ++
            "  to be unsliced. `trk show <id>` for any of them; the full record is in git history.\n", .{});
    }

    /// `compactedMemberBlock`'s machine half: `,"compacted_members":[...]`,
    /// always emitted at the root (empty array included) so a consumer branches
    /// on the array's LENGTH and not on whether the key exists. Named
    /// `compacted_members`, not `compacted`, because a tombstone root already
    /// carries `"compacted": true` in the same object.
    fn compactedMembersJson(self: *Cli, arc: Ulid) Error!void {
        const gpa = self.gpa;
        const members = try self.store.compactedMembers(gpa, arc);
        defer gpa.free(members);
        try self.write(",\"compacted_members\":[");
        for (members, 0..) |tb, i| {
            if (i != 0) try self.write(",");
            try self.tombstoneJsonHead(tb);
            try self.print(",\"collected_ts\":{d}}}", .{tb.ts});
        }
        try self.write("]");
    }

    /// `trk tree --json`: nested `{id,short,title,state,[via,seq,]
    /// [arc facts,]children}` with the same child order as the text view (an
    /// arc: members then prereqs, by arc seq; below: prereqs by id). A node
    /// reached again carries `"seen":true` and no children, exactly where the
    /// text view prints `(↑ seen)`. `via` (children only) is `"in"` for a
    /// direct member of the parent arc (with its `seq`) and `"needs"` for a
    /// prereq. Arc nodes carry `arcFactsJson`.
    fn treeJson(self: *Cli, id: Ulid, is_root: bool, kid: ?Kid, tc: *TreeCtx) Error!void {
        const gpa = self.gpa;
        try self.taskRefOpen(id);
        if (kid) |k| {
            if (k.seq) |q| {
                try self.print(",\"via\":\"in\",\"seq\":{d}", .{q});
            } else try self.write(",\"via\":\"needs\"");
        }
        try self.arcFactsJson(id, tc);
        if (self.store.isDecision(id)) try self.write(",\"decision\":true");
        const is_arc = self.store.isArc(id);
        // Forest: an arc expands wherever it is a root or a direct member; one
        // reached by a prereq edge is a reference to its own place.
        const as_arc = if (tc.forest) is_arc and (kid == null or kid.?.seq != null) else is_root;
        if ((tc.forest and is_arc and !as_arc) or tc.repeat(id, is_arc)) {
            try self.write(",\"seen\":true}");
            return;
        }
        const saved = try tc.enter(gpa, id, as_arc);
        defer tc.leave(gpa, saved);

        const kids = try self.treeKids(id, as_arc);
        defer gpa.free(kids);
        try self.write(",\"children\":[");
        for (kids, 0..) |c, i| {
            if (i != 0) try self.write(",");
            try self.treeJson(c.id, false, c, tc);
        }
        try self.write("]");
        // Root of `tree <id>` only: `children` at a non-root node is a prereq
        // list, and a graduated arc member is not a prereq of anything here.
        if (is_root and !tc.forest) try self.compactedMembersJson(id);
        try self.write("}");
    }

    // ----------------------------------------------------------- arc helpers

    /// Count of remaining (open/blocked/claimed/submitted) tasks in NO arc — the render header's
    /// drift number. Wraps `Store.arcless`, filtered to `isRemaining` (a
    /// done/dropped/archived arc-less task isn't "not yet sorted" drift, it's
    /// just finished).
    fn arclessRemainingCount(self: *Cli) Error!usize {
        const ids = try self.store.arcless(self.gpa);
        defer self.gpa.free(ids);
        var n: usize = 0;
        for (ids) |id| {
            if (isRemaining(self.store.get(id).?.state)) n += 1;
        }
        return n;
    }

    /// Every arc (every id `isArc` is true for — declared, an `in.arc` target,
    /// or a back-compat `arc:` tag), sorted by (stored root priority, id; never `needs`-lifted). This is
    /// what earns a task its own "## <title>" render section, INCLUDING a
    /// declared-but-zero-member arc (it renders as a header with no bullets).
    fn collectArcs(self: *Cli) Error![]Ulid {
        const gpa = self.gpa;
        const out = try self.store.arcRoots(gpa);
        const Ctx = struct {
            cli: *Cli,
            fn less(c: @This(), x: Ulid, y: Ulid) bool {
                const tx = c.cli.store.get(x).?;
                const ty = c.cli.store.get(y).?;
                const px = model.rankOf(tx.priority);
                const py = model.rankOf(ty.priority);
                if (px != py) return px < py;
                return x.order(y) == .lt;
            }
        };
        std.sort.pdq(Ulid, out, Ctx{ .cli = self }, Ctx.less);
        return out;
    }

    /// Order an arc's members by (seq-in-this-arc, id). Direct members carry an
    /// explicit seq; reachability-only members (a shared prereq) get the
    /// sentinel max so they sort after the explicitly-ordered ones.
    fn orderMembers(self: *Cli, arc: Ulid, members: []const Ulid) Error![]Ulid {
        const out = try self.gpa.dupe(Ulid, members);
        errdefer self.gpa.free(out);
        try sortByArcSeqThenId(self, arc, out);
        return out;
    }

    // ----------------------------------------------------------- show

    /// Does citation `s` name tombstone `tb` — by full id, by frozen short id,
    /// or by a prefix of either? The predicate `Store.lookupTombstone` counts
    /// with; re-exposed here so the ambiguity listing prints exactly the rows
    /// that were counted (a listing computed by a DIFFERENT rule than the count
    /// is how "N matches" ends up printing a different number of lines).
    fn tombstoneCited(s: []const u8, tb: *const tracker.store.Tombstone) bool {
        return Store.citationMatches(s, &tb.id.text) or
            (tb.short != null and Store.citationMatches(s, tb.short.?));
    }

    /// The human view for an id that resolved in the TOMBSTONE index rather
    /// than the live store (01M2M2K1J).
    ///
    /// Deliberately NOT shaped like the live view. The whole defect this closes
    /// is two different facts rendering identically, so the fix must not create
    /// a third: every line here is prefixed `compacted:` or sits under a banner
    /// that says COMPACTED in the first three words, and there is no `state:
    /// open`-shaped line anyone could skim as live. A reader who sees this
    /// output and a reader who sees a live task cannot mistake one for the
    /// other even at a glance.
    ///
    /// Split into `tombstoneRecord` + `tombstoneFooter` so `tree` can slot its
    /// graduated-member listing BETWEEN them (01M29P5T7), rather than after a
    /// paragraph that reads like the end of the output. The halves are never
    /// printed alone — a footer with no record, or a record with no footer,
    /// would be a third way for this to read wrong.
    fn showTombstone(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        try self.tombstoneRecord(tb);
        try self.tombstoneFooter(tb);
    }

    fn tombstoneRecord(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        try self.print("COMPACTED — {s} existed and is no longer in the live store.\n\n", .{&tb.id.text});
        try self.print("id:        {s}\n", .{&tb.id.text});
        if (tb.short) |s| try self.print("short:     {s}\n", .{s});
        try self.print("title:     {s}\n", .{if (tb.title.len != 0) tb.title else "(not recorded)"});
        try self.print("was:       {s}\n", .{tb.reason.token()});
        if (tb.arcs.len != 0) {
            try self.write("arcs:      ");
            for (tb.arcs, 0..) |arc, i| {
                if (i != 0) try self.write(" ");
                try self.print("{s}", .{&arc.text});
            }
            try self.write("\n");
        }
        if (tb.isDecision()) try self.write("decision:  yes\n");
        if (tb.ruled_by) |by| try self.print("ruled by:  {s}\n", .{by});
        if (tb.cites.len != 0) {
            try self.write("cites:     ");
            for (tb.cites, 0..) |c, i| {
                if (i != 0) try self.write(" ");
                try self.print("{s}", .{c});
            }
            try self.write("\n");
        }
        if (tb.ts != 0) {
            var buf: [32]u8 = undefined;
            try self.print("collected: {s} UTC\n", .{fmtTs(tb.ts, &buf)});
        }
        try self.print("record:    {s}\n", .{tb.src.token()});
    }

    fn tombstoneFooter(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        try self.print(
            "\nThis is NOT a dangling citation: the id was real, the work closed, and `trk compact`\n" ++
                "physically GC'd the task out of .tracker/. Do not \"fix\" a reference to it. The full\n" ++
                "record — events and edges, and the body if none is shown above — is still in git\n" ++
                "history and in .tracker/backup/:\n" ++
                "  git log --all -p -- .tracker/{s} | grep {s}\n",
            .{ tracker.store.log_name, &tb.id.text },
        );
    }

    /// `--json` for a tombstone. Carries `"compacted": true` — a field the live
    /// view never emits — so a machine reader branches on a key rather than on
    /// the absence of one.
    fn showTombstoneJson(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        try self.tombstoneJsonOpen(tb);
        try self.write("}\n");
    }

    /// The `,"decision":true,"ruled_by":..,"cites":[..]` run for a tombstone
    /// object; each key only when recorded. Shared by `show` and `list`.
    fn tombstoneRulingJson(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        if (tb.isDecision()) try self.write(",\"decision\":true");
        if (tb.ruled_by) |by| {
            try self.write(",\"ruled_by\":");
            try self.writeJsonString(by);
        }
        if (tb.cites.len != 0) {
            try self.write(",\"cites\":[");
            for (tb.cites, 0..) |c, i| {
                if (i != 0) try self.write(",");
                try self.writeJsonString(c);
            }
            try self.write("]");
        }
    }

    /// The opening of every compacted-task JSON object, `{"compacted":true,`
    /// through `"was"` — shared by the full record (`tombstoneJsonOpen`) and a
    /// tree's `compacted_members` rows, so the two cannot disagree on a field.
    fn tombstoneJsonHead(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        try self.write("{\"compacted\":true,\"id\":\"");
        try self.write(&tb.id.text);
        try self.write("\",\"short\":");
        if (tb.short) |s| try self.writeJsonString(s) else try self.write("null");
        try self.write(",\"title\":");
        try self.writeJsonString(tb.title);
        try self.write(",\"was\":");
        try self.writeJsonString(tb.reason.token());
    }

    /// `showTombstoneJson` without its closing brace + newline, so `tree --json`
    /// can add `"compacted_members"` to the same object (01M29P5T7).
    fn tombstoneJsonOpen(self: *Cli, tb: *const tracker.store.Tombstone) Error!void {
        try self.tombstoneJsonHead(tb);
        try self.write(",\"arcs\":[");
        for (tb.arcs, 0..) |arc, i| {
            if (i != 0) try self.write(",");
            try self.print("\"{s}\"", .{&arc.text});
        }
        try self.write("]");
        // Same shape as `showJson`: `decision` only when true; ruling fields
        // only when recorded (absent = unknown, e.g. a pre-01M8NRG4R record).
        try self.tombstoneRulingJson(tb);
        try self.write(",\"src\":");
        try self.writeJsonString(tb.src.token());
        try self.print(",\"collected_ts\":{d}", .{tb.ts});
    }

    /// Which part of a body `show` prints: `--head N` / `--tail N` (LINES) or
    /// `--match <term> [--context N]` (the paragraphs containing the term).
    const BodySlice = union(enum) {
        full,
        head: usize,
        tail: usize,
        match: struct { term: []const u8, ctx: usize },
    };

    /// The kept line window `[from, to)` of an `n`-line body under a head/tail slice.
    fn sliceWindow(n: usize, slice: BodySlice) struct { from: usize, to: usize } {
        return switch (slice) {
            .head => |k| .{ .from = 0, .to = @min(n, k) },
            .tail => |k| .{ .from = n -| k, .to = n },
            else => .{ .from = 0, .to = n },
        };
    }

    /// One `--match` hit: a run of body lines `[start, end)` (0-based, `end`
    /// exclusive) — a matching paragraph plus `--context` lines either side,
    /// overlapping runs merged.
    const MatchRange = struct { start: usize, end: usize };

    /// A paragraph is a maximal run of non-blank lines. Those containing `term`
    /// (case-insensitive) are kept, widened by `ctx` lines, and merged.
    fn matchRanges(self: *Cli, lines: []const []const u8, term: []const u8, ctx: usize) Error![]MatchRange {
        var out: std.ArrayList(MatchRange) = .empty;
        errdefer out.deinit(self.gpa);
        var i: usize = 0;
        while (i < lines.len) {
            if (std.mem.trim(u8, lines[i], " \t\r").len == 0) {
                i += 1;
                continue;
            }
            const ps = i;
            var hit = false;
            while (i < lines.len and std.mem.trim(u8, lines[i], " \t\r").len != 0) : (i += 1) {
                if (std.ascii.findIgnoreCase(lines[i], term) != null) hit = true;
            }
            if (!hit) continue;
            const lo = ps -| ctx;
            const hi = @min(lines.len, i + ctx);
            if (out.items.len != 0 and lo <= out.items[out.items.len - 1].end) {
                out.items[out.items.len - 1].end = @max(out.items[out.items.len - 1].end, hi);
            } else try out.append(self.gpa, .{ .start = lo, .end = hi });
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// A body's lines for slicing/matching: trailing `\r`/`\n` dropped, and one
    /// trailing `\r` stripped per line, so a CRLF body slices like an LF one.
    fn bodyLines(self: *Cli, body: []const u8) Error![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        errdefer lines.deinit(self.gpa);
        const trimmed = std.mem.trimEnd(u8, body, "\r\n");
        if (trimmed.len != 0) {
            var it = std.mem.splitScalar(u8, trimmed, '\n');
            while (it.next()) |l| try lines.append(self.gpa, std.mem.trimEnd(u8, l, "\r"));
        }
        return lines.toOwnedSlice(self.gpa);
    }

    /// The indented text-view body (`  line` per line); under `--head`/`--tail`
    /// the kept lines with an elision marker on the side that was cut; under
    /// `--match`, `  <line>: text` runs separated by `  --`. A SLICED body is
    /// whole lines only: its trailing newline (and CR) is dropped even when
    /// nothing is cut; an unsliced body prints byte-exact. `empty` is what an
    /// empty body prints.
    fn printBodyText(self: *Cli, body: []const u8, slice: BodySlice, empty: []const u8) Error!void {
        if (body.len == 0) return self.print("  {s}\n", .{empty});
        if (slice == .full) {
            var it = std.mem.splitScalar(u8, body, '\n');
            while (it.next()) |line| try self.print("  {s}\n", .{line});
            return;
        }
        const lines = try self.bodyLines(body);
        defer self.gpa.free(lines);
        if (slice == .match) {
            const ranges = try self.matchRanges(lines, slice.match.term, slice.match.ctx);
            defer self.gpa.free(ranges);
            if (ranges.len == 0) return self.print("  (no paragraph matches '{s}')\n", .{slice.match.term});
            for (ranges, 0..) |r, n| {
                if (n != 0) try self.write("  --\n");
                for (lines[r.start..r.end], r.start..) |l, ln| try self.print("  {d}: {s}\n", .{ ln + 1, l });
            }
            return;
        }
        const w = sliceWindow(lines.len, slice);
        const cut_n = lines.len - (w.to - w.from);
        if (cut_n != 0 and slice == .tail) try self.print("  [... {d} earlier line(s) elided]\n", .{cut_n});
        for (lines[w.from..w.to]) |l| try self.print("  {s}\n", .{l});
        if (cut_n != 0 and slice == .head) try self.print("  [... {d} more line(s) elided]\n", .{cut_n});
    }

    fn joinLines(self: *Cli, lines: []const []const u8, out: *std.ArrayList(u8)) Error!void {
        for (lines, 0..) |l, k| {
            if (k != 0) try out.append(self.gpa, '\n');
            try out.appendSlice(self.gpa, l);
        }
    }

    /// The JSON `"body":` value for `slice`, plus `,"body_elided":N` (lines
    /// cut) only when something was. `full` writes the body unchanged; a
    /// head/tail body is its kept lines joined by `\n` (no trailing newline).
    /// Under `--match`, `body` is the kept runs joined by `\n--\n` and
    /// `,"body_match":[{"line":N,"text":..}]` lists each run with its first
    /// (1-based) line number.
    fn writeBodyJson(self: *Cli, body: []const u8, slice: BodySlice) Error!void {
        if (slice == .full) return self.writeJsonString(body);
        const lines = try self.bodyLines(body);
        defer self.gpa.free(lines);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(self.gpa);
        if (slice == .match) {
            const ranges = try self.matchRanges(lines, slice.match.term, slice.match.ctx);
            defer self.gpa.free(ranges);
            for (ranges, 0..) |r, n| {
                if (n != 0) try joined.appendSlice(self.gpa, "\n--\n");
                try self.joinLines(lines[r.start..r.end], &joined);
            }
            try self.writeJsonString(joined.items);
            try self.write(",\"body_match\":[");
            for (ranges, 0..) |r, n| {
                if (n != 0) try self.write(",");
                try self.print("{{\"line\":{d},\"text\":", .{r.start + 1});
                var one: std.ArrayList(u8) = .empty;
                defer one.deinit(self.gpa);
                try self.joinLines(lines[r.start..r.end], &one);
                try self.writeJsonString(one.items);
                try self.write("}");
            }
            try self.write("]");
            return;
        }
        const w = sliceWindow(lines.len, slice);
        try self.joinLines(lines[w.from..w.to], &joined);
        try self.writeJsonString(joined.items);
        const cut_n = lines.len - (w.to - w.from);
        if (cut_n != 0) try self.print(",\"body_elided\":{d}", .{cut_n});
    }

    /// Which side made an ambiguous id ambiguous: several LIVE ids share the
    /// prefix, or (no live match) several COMPACTED ones do.
    const AmbSide = enum { live, compacted };

    /// How one `show` argument resolved. Live always wins over the tombstone
    /// index; `absent` is an id neither knows (or that is not id-shaped).
    const Resolution = union(enum) { live: Ulid, compacted: *const tracker.store.Tombstone, absent, ambiguous: AmbSide };

    /// Classify `want`. A VERDICT about the id (no such task, ambiguous,
    /// malformed, flag-shaped) becomes a `Resolution` and its resolve diagnostics
    /// are rewound; anything else (OOM, write failure) propagates untouched, so
    /// the exit stays 3 and `out` is not rewritten behind the caller's back.
    fn classify(self: *Cli, want: []const u8) Error!Resolution {
        // A `-`-leading token is a flag-shaped line, never an id (`resolve`
        // would refuse it as a misspelled flag): an absent row, not an abort.
        if (want.len != 0 and want[0] == '-') return .absent;
        const mark = self.out.items.len;
        const id = self.resolve(want) catch |e| switch (e) {
            error.AmbiguousId => {
                self.out.shrinkRetainingCapacity(mark);
                return .{ .ambiguous = .live };
            },
            error.BadId => {
                self.out.shrinkRetainingCapacity(mark);
                return .absent;
            },
            error.NoSuchId => {
                self.out.shrinkRetainingCapacity(mark);
                return switch (self.store.lookupTombstone(want)) {
                    .none => .absent,
                    .ambiguous => .{ .ambiguous = .compacted },
                    .one => |tb| .{ .compacted = tb },
                };
            },
            else => return e,
        };
        return .{ .live = id };
    }

    /// At most this many candidates are listed for an ambiguous id; the rest
    /// are counted ("and N more" / `candidates_total`).
    const max_candidates = 20;

    /// The candidates that made `want` ambiguous on `side` — live ids sharing
    /// the prefix, or the compacted ones the tombstone matcher counted, never
    /// both. Text: `  <short>  <title>` lines (+ `... and N more`); JSON: the
    /// `,"candidates":[{id,short,title,compacted?}],"candidates_total":N` run.
    fn writeCandidates(self: *Cli, want: []const u8, json: bool, side: AmbSide) Error!void {
        var n: usize = 0;
        var total: usize = 0;
        if (json) try self.write(",\"candidates\":[");
        if (side == .live) {
            const ids = try self.store.allIds(self.gpa);
            defer self.gpa.free(ids);
            for (ids) |id| {
                if (!Store.citationMatches(want, &id.text)) continue;
                total += 1;
                if (n >= max_candidates) continue;
                const t = self.store.get(id).?;
                var sb: [ulid.len]u8 = undefined;
                const sid = try self.shortId(id, &sb);
                if (json) {
                    if (n != 0) try self.write(",");
                    try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":", .{ &id.text, sid });
                    try self.writeJsonString(t.title);
                    try self.write("}");
                } else try self.print("  {s}  {s}\n", .{ sid, t.title });
                n += 1;
            }
        } else {
            for (self.store.tombstones.items) |*tb| {
                if (!tombstoneCited(want, tb)) continue;
                total += 1;
                if (n >= max_candidates) continue;
                if (json) {
                    if (n != 0) try self.write(",");
                    try self.print("{{\"id\":\"{s}\",\"short\":", .{&tb.id.text});
                    if (tb.short) |sh| try self.writeJsonString(sh) else try self.write("null");
                    try self.write(",\"title\":");
                    try self.writeJsonString(tb.title);
                    try self.write(",\"compacted\":true}");
                } else try self.print("  compacted: {s}  {s}\n", .{ tb.short orelse &tb.id.text, tb.title });
                n += 1;
            }
        }
        if (json) {
            try self.print("],\"candidates_total\":{d}", .{total});
        } else if (total > n) try self.print("  ... and {d} more\n", .{total - n});
    }

    /// Insert `"query":<want>,"resolution":"<kind>"` right after the `{` of the
    /// object at `out[mark..]` (comma-joined to what follows, if anything).
    fn injectResolution(self: *Cli, mark: usize, want: []const u8, kind: []const u8) Error!void {
        var pre: std.ArrayList(u8) = .empty;
        defer pre.deinit(self.gpa);
        try pre.appendSlice(self.gpa, "\"query\":");
        const save = self.out;
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(self.gpa);
        self.out = &tmp;
        defer self.out = save;
        try self.writeJsonString(want);
        try pre.appendSlice(self.gpa, tmp.items);
        try pre.appendSlice(self.gpa, ",\"resolution\":\"");
        try pre.appendSlice(self.gpa, kind);
        try pre.append(self.gpa, '"');
        if (save.items[mark + 1] != '}' and save.items[mark + 1] != ',') try pre.append(self.gpa, ',');
        try save.insertSlice(self.gpa, mark + 1, pre.items);
    }

    fn fieldsWant(fields: []const []const u8, key: []const u8) bool {
        for (fields) |f| if (std.mem.eql(u8, f, key)) return true;
        return false;
    }

    /// `trk show <id>...` / `--ids -` / `--id <id>` — one task's detail, or several.
    ///
    /// ONE positional id keeps the original verb: bare object in `--json`, exit
    /// 0 live / 2 compacted / 1 unknown. SEVERAL ids, `--ids -` (ids on stdin,
    /// one per line) or `--id <id>` (the repeatable flag form, which forces this
    /// mode even for one id — the MCP `ids` array) is the RESOLUTION model:
    /// each id is a row carrying its verdict (`live`, `compacted`, `absent`,
    /// `ambiguous`+candidates), in argument order (`==> <id> <==` blocks, or one
    /// `--json` array where every row has `query` + `resolution`). A miss never
    /// aborts the others. Exit 0 when every id resolved (live OR compacted), 1
    /// when any was absent or ambiguous, 3 only when trk could not operate.
    fn cmdShow(self: *Cli, args: []const []const u8) Error!void {
        const usage_msg = "trk: usage: trk show <id>... | --ids - [--body | --json] [--head N | --tail N | --match <term> [--context N]] [--fields <k>,...]\n";
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(self.gpa);
        var stdin_buf: std.ArrayList(u8) = .empty;
        defer stdin_buf.deinit(self.gpa);
        var raw_body = false;
        var json = false;
        var slice: BodySlice = .full;
        var ctx: ?usize = null;
        var fields: std.ArrayList([]const u8) = .empty;
        defer fields.deinit(self.gpa);
        var from_stdin = false;
        var force_multi = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "--body")) {
                raw_body = true;
            } else if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--fields")) {
                try self.parseFields(&fields, try self.flagVal(args, &i, "--fields"), &show_keys);
            } else if (std.mem.eql(u8, a, "--id")) {
                try ids.append(self.gpa, try self.flagVal(args, &i, "--id"));
                force_multi = true;
            } else if (std.mem.eql(u8, a, "--ids")) {
                const v = try self.flagVal(args, &i, "--ids");
                if (!std.mem.eql(u8, v, "-")) {
                    try self.write("trk: --ids takes `-` (read ids from stdin, one per line)\n");
                    return error.UsageError;
                }
                from_stdin = true;
            } else if (std.mem.eql(u8, a, "--head") or std.mem.eql(u8, a, "--tail")) {
                if (slice != .full) {
                    try self.write("trk: --head, --tail and --match are mutually exclusive (and each takes one value)\n");
                    return error.UsageError;
                }
                const n = try self.parseUsize(try self.flagVal(args, &i, a));
                if (n == 0) {
                    try self.write("trk: --head/--tail take a line count of at least 1\n");
                    return error.UsageError;
                }
                slice = if (a[2] == 'h') .{ .head = n } else .{ .tail = n };
            } else if (std.mem.eql(u8, a, "--match")) {
                if (slice != .full) {
                    try self.write("trk: --head, --tail and --match are mutually exclusive (and each takes one value)\n");
                    return error.UsageError;
                }
                const term = try self.flagVal(args, &i, "--match");
                if (std.mem.trim(u8, term, " \t\r\n").len == 0) {
                    try self.write("trk: --match needs a non-empty term\n");
                    return error.UsageError;
                }
                slice = .{ .match = .{ .term = term, .ctx = 0 } };
            } else if (std.mem.eql(u8, a, "--context")) {
                ctx = try self.parseUsize(try self.flagVal(args, &i, "--context"));
            } else if (a.len > 1 and a[0] == '-') {
                return self.unknownFlag(a);
            } else {
                try ids.append(self.gpa, a);
            }
        }
        if (ctx) |c| {
            if (slice != .match) {
                try self.write("trk: --context only applies to --match\n");
                return error.UsageError;
            }
            slice.match.ctx = c;
        }
        if (from_stdin) {
            // One read, all ids; the slices below borrow from `stdin_buf`.
            stdin_buf = try self.readStdinAll("--ids", "pipe ids in, one per line");
            var lines = std.mem.splitScalar(u8, stdin_buf.items, '\n');
            while (lines.next()) |l| {
                const t = std.mem.trim(u8, l, " \t\r");
                if (t.len != 0) try ids.append(self.gpa, t);
            }
        }
        if ((ids.items.len == 0 and !from_stdin) or (raw_body and json)) {
            try self.write(usage_msg);
            return error.UsageError;
        }
        try self.checkFields(fields.items, json, null);
        // `--body` is the raw round-trip bytes (`| trk edit --replace-body -`):
        // an elision marker, a match listing, a field selection or a
        // concatenation of several bodies in it would be written back into a task.
        if (raw_body and (slice != .full or ids.items.len > 1 or from_stdin or force_multi or fields.items.len != 0)) {
            try self.write("trk: --body prints one task's raw body for an edit round-trip; it cannot combine with --head/--tail/--match, --fields, --ids, --id or several ids\n");
            return error.UsageError;
        }
        if (ids.items.len == 1 and !from_stdin and !force_multi) {
            // `query`/`resolution`/`candidates*` exist only on resolution rows.
            for ([_][]const u8{ "query", "resolution", "candidates", "candidates_total" }) |k| {
                if (fieldsWant(fields.items, k)) {
                    try self.print("trk: --fields {s} is a resolution-row key: one positional id is a bare object; " ++
                        "use --id <id> (or several ids / --ids -) for resolution rows\n", .{k});
                    return error.UsageError;
                }
            }
        }
        if (ids.items.len == 1 and !from_stdin and !force_multi) return self.showOne(ids.items[0], raw_body, json, slice, fields.items);

        // Resolution form. Nothing to resolve (empty `--ids -`) is an empty
        // answer, not an error.
        if (ids.items.len == 0) {
            if (json) try self.write("[]\n");
            return;
        }
        // The effective ranks are one fold of the whole graph: compute them
        // once for every row instead of once per id.
        self.eff = try self.store.effectiveRanks(self.gpa);
        defer {
            self.eff.?.deinit(self.gpa);
            self.eff = null;
        }
        var absent: usize = 0;
        var ambiguous: usize = 0;
        if (json) try self.write("[");
        for (ids.items, 0..) |a, n| {
            const res = try self.classify(a);
            if (json) {
                if (n != 0) try self.write(",");
            } else {
                if (n != 0) try self.write("\n");
                try self.print("==> {s} <==\n", .{a});
            }
            const mark = self.out.items.len;
            switch (res) {
                .live => |id| {
                    try self.showLive(id, false, json, slice);
                    if (json) {
                        try self.narrowShown(mark, fields.items, id);
                        if (self.out.items[self.out.items.len - 1] == '\n') self.out.items.len -= 1;
                        try self.injectResolution(mark, a, "live");
                    }
                },
                .compacted => |tb| {
                    self.showCompacted(tb, false, json, slice) catch |e| {
                        if (e != error.CompactedId) return e;
                    };
                    if (json) {
                        try self.narrowShown(mark, fields.items, null);
                        if (self.out.items[self.out.items.len - 1] == '\n') self.out.items.len -= 1;
                        try self.injectResolution(mark, a, "compacted");
                    }
                },
                .absent => {
                    absent += 1;
                    if (json) {
                        try self.write("{}");
                        try self.injectResolution(mark, a, "absent");
                    } else try self.print("absent: no task matches '{s}'\n", .{a});
                },
                .ambiguous => |side| {
                    ambiguous += 1;
                    if (json) {
                        // `{,"candidates":..}`: `injectResolution` joins its
                        // pair to the leading comma already there.
                        try self.write("{");
                        try self.writeCandidates(a, true, side);
                        try self.write("}");
                        try self.injectResolution(mark, a, "ambiguous");
                    } else {
                        try self.print("ambiguous: '{s}' matches several tasks:\n", .{a});
                        try self.writeCandidates(a, false, side);
                    }
                },
            }
        }
        if (json) try self.write("]\n");
        if (absent + ambiguous != 0) {
            try self.warn.print(self.gpa, "trk: {d} of {d} ids did not resolve ({d} absent, {d} ambiguous)\n", .{ absent + ambiguous, ids.items.len, absent, ambiguous });
            return if (absent != 0) error.NoSuchId else error.AmbiguousId;
        }
    }

    /// Narrow the shown `--json` object at `out[mark..]` (trailing newline
    /// included) to `fields`; `live_id` supplies the virtual `rank`. No-op
    /// without `--fields`. Re-appends the newline it trimmed.
    fn narrowShown(self: *Cli, mark: usize, fields: []const []const u8, live_id: ?Ulid) Error!void {
        if (fields.len == 0) return;
        if (self.out.items[self.out.items.len - 1] == '\n') self.out.items.len -= 1;
        var rank_buf: [16]u8 = undefined;
        var rank: ?[]const u8 = null;
        if (live_id) |id| if (fieldsWant(fields, "rank")) {
            const own = self.eff == null;
            if (own) self.eff = try self.store.effectiveRanks(self.gpa);
            defer if (own) {
                self.eff.?.deinit(self.gpa);
                self.eff = null;
            };
            rank = try self.rankText(id, &rank_buf);
            try self.projectRow(mark, fields, rank);
            try self.write("\n");
            return;
        };
        try self.projectRow(mark, fields, rank);
        try self.write("\n");
    }

    /// One id's show, narrowed to `fields` under `--json --fields`: the whole
    /// single-id verb (live view, or the compacted path with its exit-2 semantics).
    fn showOne(self: *Cli, want: []const u8, raw_body: bool, json: bool, slice: BodySlice, fields: []const []const u8) Error!void {
        const mark = self.out.items.len;
        var compacted = false;
        self.showOneRaw(want, raw_body, json, slice) catch |e| {
            if (e != error.CompactedId) return e;
            compacted = true;
        };
        if (fields.len != 0 and json) {
            const live_id: ?Ulid = if (compacted) null else try self.resolve(want);
            try self.narrowShown(mark, fields, live_id);
        }
        if (compacted) return error.CompactedId;
    }

    fn showOneRaw(self: *Cli, want: []const u8, raw_body: bool, json: bool, slice: BodySlice) Error!void {
        // A live miss is not yet a verdict: the id may have been COMPACTED
        // (01M2M2K1J). `resolve` has already appended its "no task matches"
        // line, so rewind `out` to the mark before printing the tombstone —
        // "no task matches" immediately followed by the task's record is the
        // confusing half of both answers rather than either one.
        const mark = self.out.items.len;
        const id = self.resolve(want) catch |e| {
            if (e != error.NoSuchId) return e;
            switch (self.store.lookupTombstone(want)) {
                .none => return e,
                .ambiguous => |n| return self.ambiguousCompacted(mark, want, n, true),
                .one => |tb| {
                    self.out.shrinkRetainingCapacity(mark);
                    return self.showCompacted(tb, raw_body, json, slice);
                },
            }
        };
        return self.showLive(id, raw_body, json, slice);
    }

    /// The COMPACTED record of `tb` (exit-2 semantics: always ends in
    /// `error.CompactedId`), its stored body sliced by `slice`.
    fn showCompacted(self: *Cli, tb: *const tracker.store.Tombstone, raw_body: bool, json: bool, slice: BodySlice) Error!void {
        // The stored final body (01M3YMBZP), read ONLY here: the
        // bodies file is never part of `load`. Null = none recorded.
        const stored = try self.store.lookupTombstoneBody(self.gpa, tb.id);
        defer if (stored) |b| self.gpa.free(b);
        if (raw_body) {
            // `--body` is the READ HALF OF A PIPE (`trk show X
            // --body | trk edit Y --replace-body -`). With a stored
            // body it prints exactly those bytes (the edit target
            // is read-only, so nothing can round-trip into the
            // compacted id). With none, stdout stays EMPTY — which
            // `--replace-body -` refuses outright — and the
            // explanation goes to stderr, never plausible bytes.
            if (stored) |b| {
                try self.write(b);
                if (b.len != 0) try self.write("\n");
            } else {
                try self.warn.print(
                    self.gpa,
                    "trk: {s} is COMPACTED and no body was recorded for it (no body line in " ++
                        ".tracker/" ++ tracker.store.tombstone_bodies_name ++ "). `trk show {s}` prints what the tombstone " ++
                        "index kept.\n",
                    .{ &tb.id.text, tb.short orelse &tb.id.text },
                );
            }
            return error.CompactedId;
        }
        if (json) {
            try self.tombstoneJsonOpen(tb);
            try self.write(",\"body\":");
            if (stored) |b| try self.writeBodyJson(b, slice) else try self.write("null");
            try self.write("}\n");
        } else {
            try self.tombstoneRecord(tb);
            try self.write("\nbody:\n");
            if (stored) |b| {
                try self.printBodyText(std.mem.trimEnd(u8, b, "\n"), slice, "");
            } else {
                try self.write("  (no body recorded)\n");
            }
            try self.tombstoneFooter(tb);
        }
        return error.CompactedId;
    }

    /// A live task's view: text, `--json` object, or `--body` raw bytes.
    fn showLive(self: *Cli, id: Ulid, raw_body: bool, json: bool, slice: BodySlice) Error!void {
        const t = self.store.get(id).?;
        if (json) return self.showJson(id, slice);

        if (raw_body) {
            // Verbatim body bytes, nothing else — the read half of a safe edit
            // round-trip: trk edit <id> --body "$(trk show <id> --body)".
            try self.write(t.body);
            if (t.body.len != 0) try self.write("\n");
            return;
        }

        try self.print("id:       {s}\n", .{&id.text});
        try self.print("title:    {s}\n", .{t.title});
        try self.print("state:    {s}\n", .{t.state.toString()});
        if (t.holder) |h| {
            var tb: [32]u8 = undefined;
            try self.print("holder:   {s} (since {s} UTC)\n", .{ h, fmtTs(t.lease_ts, &tb) });
        }
        {
            var own: ?Store.EffectiveRanks = null;
            defer if (own) |*o| o.deinit(self.gpa);
            const effp: *Store.EffectiveRanks = if (self.eff) |*e| e else blk: {
                own = try self.store.effectiveRanks(self.gpa);
                break :blk &own.?;
            };
            const e = effp.get(id);
            if (t.priority != 0)
                try self.print("priority: {d}", .{t.priority})
            else
                try self.print("priority: unset (ranks {d}", .{model.default_priority});
            if (e.lifted_by) |l| {
                var lb: [ulid.len]u8 = undefined;
                try self.print("{s}effective {d} via {s})\n", .{ if (t.priority != 0) " (" else "; ", e.rank, try self.shortId(l, &lb) });
            } else if (t.priority != 0) {
                try self.write("\n");
            } else try self.write(")\n");
        }

        // Tags
        try self.write("tags:     ");
        if (t.tags.items.len == 0) {
            try self.write("(none)\n");
        } else {
            for (t.tags.items, 0..) |tg, i| {
                if (i != 0) try self.write(" ");
                try self.print("#{s}", .{tg});
            }
            try self.write("\n");
        }

        // Body
        try self.write("body:\n");
        try self.printBodyText(t.body, slice, "(empty)");

        // Prereqs (tasks this task needs)
        try self.write("\nprereqs (needs):\n");
        {
            var found = false;
            for (try self.store.needsFrom(id)) |e| {
                found = true;
                const pre = self.store.get(e.to).?;
                var sb: [ulid.len]u8 = undefined;
                if (self.store.isArc(e.to)) {
                    // The gate is the ROOT's state (the completion judgment);
                    // drain progress is shown as context, not as the gate.
                    const p = try self.store.arcProgress(e.to);
                    try self.print("  {s} {s}  arc: {s}  ({d}/{d} done", .{
                        self.markerFor(e.to, pre.state), try self.shortId(e.to, &sb), pre.title, p.done, p.total,
                    });
                    // `arcProgress` counts LIVE members only — it walks `ins`,
                    // and compaction deleted the edges along with the members
                    // (01M29P5T7). So a fully-built, fully-graduated arc reads
                    // `(0/0 done)`, which is what an unsliced one reads too.
                    // Appended only when non-zero: the common line must not
                    // grow a `+0` on every arc.
                    const gone = try self.store.compactedMembers(self.gpa, e.to);
                    defer self.gpa.free(gone);
                    if (gone.len != 0) try self.print(", +{d} compacted", .{gone.len});
                    try self.write(")\n");
                } else {
                    try self.print("  {s} {s}  {s}\n", .{
                        self.markerFor(e.to, pre.state), try self.shortId(e.to, &sb), pre.title,
                    });
                }
            }
            if (!found) try self.write("  (none)\n");
        }

        // Dependents (tasks that need this one)
        try self.write("\ndependents (needs this):\n");
        {
            const rdeps = try self.store.reverseDeps(self.gpa, id);
            defer self.gpa.free(rdeps);
            if (rdeps.len == 0) {
                try self.write("  (none)\n");
            } else {
                for (rdeps) |dep_id| {
                    const dep_t = self.store.get(dep_id).?;
                    var sb: [ulid.len]u8 = undefined;
                    try self.print("  {s} {s}  {s}\n", .{
                        self.markerFor(dep_id, dep_t.state), try self.shortId(dep_id, &sb), dep_t.title,
                    });
                }
            }
        }

        // Arcs
        try self.write("\narcs:\n");
        {
            const arcs = try self.store.arcsOf(self.gpa, id);
            defer self.gpa.free(arcs);
            if (arcs.len == 0) {
                try self.write("  (none)\n");
            } else {
                for (arcs) |arc_id| {
                    const arc_t = self.store.get(arc_id).?;
                    var sb: [ulid.len]u8 = undefined;
                    const seq = try self.seqFor(id, arc_id);
                    if (seq) |s| {
                        try self.print("  {s}  {s}  seq={d}\n", .{
                            try self.shortId(arc_id, &sb), arc_t.title, s,
                        });
                    } else {
                        try self.print("  {s}  {s}\n", .{
                            try self.shortId(arc_id, &sb), arc_t.title,
                        });
                    }
                }
            }
        }

        // Decisions: what this task raised, or — if it IS one — who raised it.
        // Only printed when there is something to say, so an ordinary task's
        // `show` is unchanged.
        if (self.store.isDecision(id)) {
            if (t.state.satisfiesPrereq()) {
                try self.print("\nDECISION — ruled ({s})\n", .{t.state.toString()});
            } else {
                try self.write("\nDECISION — a fork awaiting a ruling\n");
            }
            const raisers = try self.store.raisersOf(self.gpa, id);
            defer self.gpa.free(raisers);
            const gone = try self.store.compactedRaisers(self.gpa, id);
            defer self.gpa.free(gone);
            if (raisers.len == 0 and gone.len == 0) {
                try self.write("  raised by: (not recorded)\n");
            } else {
                try self.write("  raised by:\n");
                for (raisers) |r| {
                    var rb: [ulid.len]u8 = undefined;
                    try self.print("    {s}  {s}\n", .{ try self.shortId(r, &rb), self.store.get(r).?.title });
                }
                // A raiser that has since been compacted still answers, from
                // the task-side `raised` field on its tombstone — the reason
                // that field is on the task side at all.
                for (gone) |tb| try self.print("    compacted: {s}  {s}\n", .{
                    tb.short orelse &tb.id.text,
                    if (tb.title.len != 0) tb.title else "(title not recorded)",
                });
            }
            if (!t.state.satisfiesPrereq()) {
                var idb: [ulid.len]u8 = undefined;
                try self.print("  resolve with: trk rule {s} \"<the ruling>\"\n", .{try self.shortId(id, &idb)});
            } else if (t.state != .dropped) {
                if (t.ruled_by) |by| {
                    try self.print("  ruled by: {s}\n", .{by});
                    for (t.cites) |c| try self.print("    cites: {s}\n", .{c});
                } else {
                    try self.write("  ruled by: (not recorded)\n");
                }
            }
        } else {
            const raised = try self.store.raisedBy(self.gpa, id);
            defer self.gpa.free(raised);
            if (raised.len != 0) {
                try self.write("\ndecisions raised by this task:\n");
                for (raised) |d| {
                    var db: [ulid.len]u8 = undefined;
                    const dt = self.store.get(d).?;
                    try self.print("  {s} {s}  {s}\n", .{
                        self.markerFor(d, dt.state), try self.shortId(d, &db), dt.title,
                    });
                }
            }
        }

        // Doc-refs
        try self.write("\ndoc-refs:\n");
        if (t.docrefs.items.len == 0) {
            try self.write("  (none)\n");
        } else {
            for (t.docrefs.items) |dr| {
                const display = self.store.docPath(dr.doc_id) orelse dr.doc_id;
                if (dr.section_id) |sec| {
                    try self.print("  {s}#{s}\n", .{ display, sec });
                } else {
                    try self.print("  {s}\n", .{display});
                }
            }
        }
    }

    /// `trk show <id> --json`: the same facts as the text view, as one object.
    fn showJson(self: *Cli, id: Ulid, slice: BodySlice) Error!void {
        const t = self.store.get(id).?;
        // One shared fold in multi-id mode (`cmdShow` sets it); own otherwise.
        const own_eff = self.eff == null;
        if (own_eff) self.eff = try self.store.effectiveRanks(self.gpa);
        defer if (own_eff) {
            self.eff.?.deinit(self.gpa);
            self.eff = null;
        };
        var sb: [ulid.len]u8 = undefined;
        try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":", .{ &id.text, try self.shortId(id, &sb) });
        try self.writeJsonString(t.title);
        try self.print(",\"state\":\"{s}\"", .{t.state.toString()});
        try self.writePriorityJson(t.priority);
        try self.appendEffectiveJson(id);
        // `decision` only when true, matching how `compacted` marks a tombstone:
        // a machine reader branches on a key rather than on the absence of one,
        // and an ordinary task's object is unchanged.
        if (self.store.isDecision(id)) try self.write(",\"decision\":true");
        if (self.store.isArc(id)) try self.write(",\"arc\":true");
        if (t.holder) |h| {
            try self.write(",\"holder\":");
            try self.writeJsonString(h);
            try self.print(",\"lease_ts\":{d}", .{t.lease_ts});
        }
        try self.write(",\"tags\":[");
        for (t.tags.items, 0..) |tg, i| {
            if (i != 0) try self.write(",");
            try self.writeJsonString(tg);
        }
        try self.write("],\"body\":");
        try self.writeBodyJson(t.body, slice);

        try self.appendEdgesJson(id);
        try self.write("}\n");
    }

    /// The edge fields of a task object — `raises`, `raised_by`, `prereqs`,
    /// `dependents`, `arcs`, `docrefs` — each always present. Shared by `show
    /// --json` and the `list`/`next` rows so the two schemas cannot drift.
    fn appendEdgesJson(self: *Cli, id: Ulid) Error!void {
        const t = self.store.get(id).?;
        // Who ruled, on a RULED decision only (an ordinary task's object is
        // unchanged). `ruled_by` is null for a ruling made before the field
        // existed — unknown provenance, not an error.
        if (self.store.isDecision(id) and t.state.satisfiesPrereq() and t.state != .dropped) {
            if (t.ruled_by) |by| {
                try self.write(",\"ruled_by\":");
                try self.writeJsonString(by);
            } else {
                try self.write(",\"ruled_by\":null");
            }
            try self.write(",\"cites\":[");
            for (t.cites, 0..) |c, n| {
                if (n != 0) try self.write(",");
                try self.writeJsonString(c);
            }
            try self.write("]");
        }
        // Provenance, both directions, always present so a consumer indexes
        // without a guard: `raises` on a task, `raised_by` on a decision.
        try self.write(",\"raises\":[");
        {
            const raised = try self.store.raisedBy(self.gpa, id);
            defer self.gpa.free(raised);
            for (raised, 0..) |d, n| {
                if (n != 0) try self.write(",");
                try self.print("\"{s}\"", .{&d.text});
            }
        }
        try self.write("],\"raised_by\":[");
        {
            const raisers = try self.store.raisersOf(self.gpa, id);
            defer self.gpa.free(raisers);
            var n: usize = 0;
            for (raisers) |r| {
                if (n != 0) try self.write(",");
                n += 1;
                try self.print("\"{s}\"", .{&r.text});
            }
            // A raiser that has since been compacted still answers, from the
            // task-side `raised` on its tombstone.
            const gone = try self.store.compactedRaisers(self.gpa, id);
            defer self.gpa.free(gone);
            for (gone) |tb| {
                if (n != 0) try self.write(",");
                n += 1;
                try self.print("\"{s}\"", .{&tb.id.text});
            }
        }
        try self.write("]");

        try self.write(",\"prereqs\":[");
        {
            var n: usize = 0;
            for (try self.store.needsFrom(id)) |e| {
                if (n != 0) try self.write(",");
                n += 1;
                try self.taskRefOpen(e.to);
                if (self.store.isArc(e.to)) {
                    const p = try self.store.arcProgress(e.to);
                    const gone = try self.store.compactedMembers(self.gpa, e.to);
                    defer self.gpa.free(gone);
                    // Always emitted, unlike the text view's conditional suffix:
                    // a machine reader wants a stable schema, a human wants a
                    // line that stays quiet when there is nothing to say.
                    try self.print(",\"arc_progress\":{{\"done\":{d},\"total\":{d},\"compacted\":{d}}}", .{ p.done, p.total, gone.len });
                }
                try self.write("}");
            }
        }
        try self.write("],\"dependents\":[");
        {
            const rdeps = try self.store.reverseDeps(self.gpa, id);
            defer self.gpa.free(rdeps);
            for (rdeps, 0..) |d, i| {
                if (i != 0) try self.write(",");
                try self.taskRefJson(d);
            }
        }
        try self.write("],\"arcs\":[");
        {
            const arcs = try self.store.arcsOf(self.gpa, id);
            defer self.gpa.free(arcs);
            for (arcs, 0..) |a, i| {
                if (i != 0) try self.write(",");
                try self.taskRefOpen(a);
                if (try self.seqFor(id, a)) |seq| try self.print(",\"seq\":{d}", .{seq});
                try self.arcHolderJson(a);
                try self.write("}");
            }
        }
        try self.write("],\"docrefs\":[");
        for (t.docrefs.items, 0..) |dr, i| {
            if (i != 0) try self.write(",");
            try self.write("{\"doc_id\":");
            try self.writeJsonString(dr.doc_id);
            if (dr.section_id) |sec| {
                try self.write(",\"section_id\":");
                try self.writeJsonString(sec);
            }
            if (self.store.docPath(dr.doc_id)) |path| {
                try self.write(",\"path\":");
                try self.writeJsonString(path);
            }
            try self.write("}");
        }
        try self.write("]");
    }

    /// `,"holder":".."` for a held arc (design.md "Held arcs"); nothing otherwise.
    fn arcHolderJson(self: *Cli, arc: Ulid) !void {
        const h = self.store.arcHolder(arc) orelse return;
        try self.write(",\"holder\":");
        try self.writeJsonString(h);
    }

    /// `{"id","short","title","state"}` for a task another object points at.
    fn taskRefJson(self: *Cli, id: Ulid) !void {
        try self.taskRefOpen(id);
        try self.write("}");
    }

    /// `taskRefJson` without its closing brace, for a caller adding fields.
    fn taskRefOpen(self: *Cli, id: Ulid) !void {
        const t = self.store.get(id).?;
        var sb: [ulid.len]u8 = undefined;
        try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":", .{ &id.text, try self.shortId(id, &sb) });
        try self.writeJsonString(t.title);
        try self.print(",\"state\":\"{s}\"", .{t.state.toString()});
    }

    // ----------------------------------------------------------- edit

    /// `trk edit <id> [--title <s>] [--replace-body <s>|--append-body <s>]
    /// [--add-tag <t>] [--rm-tag <t>] [--add-doc <d>] [--rm-doc <d>] [--priority <n>]`
    ///
    /// There is deliberately NO `--body`. A body edit has two directions and
    /// the tool's other paired mutations (`--add-tag`/`--rm-tag`,
    /// `--add-doc`/`--rm-doc`, `dep`/`undep`) all REFUSE a default, so the
    /// caller names the direction. `--body` was the one flag that implied one,
    /// and it implied the DESTRUCTIVE one — it is removed rather than
    /// deprecated, because an honored-with-a-warning replace still destroys the
    /// body while the warning scrolls past in an agent's tool output (task
    /// 01M0QJ8K4, six measured body losses).
    fn cmdEdit(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) {
            try self.write("trk: usage: trk edit <id> [--title <s>] [--replace-body <s>|--append-body <s>]\n" ++
                "            [--add-tag <t> ...] [--rm-tag <t> ...] [--add-doc <d> ...] [--rm-doc <d> ...] [--priority <n>]\n");
            return error.MissingArgument;
        }
        const id = try self.resolve(args[0]);

        var new_title: ?[]const u8 = null;
        var body_text: ?[]const u8 = null;
        var body_append = false;
        var body_flag: []const u8 = "";
        var priority: ?i32 = null;
        // Set when the body flag's `-` read stdin into a fresh allocation (see bodyArg).
        var body_owned = false;
        defer if (body_owned) self.gpa.free(body_text.?);
        var add_tags: std.ArrayList([]const u8) = .empty;
        defer add_tags.deinit(self.gpa);
        var rm_tags: std.ArrayList([]const u8) = .empty;
        defer rm_tags.deinit(self.gpa);
        var add_docs: std.ArrayList([]const u8) = .empty;
        defer add_docs.deinit(self.gpa);
        var rm_docs: std.ArrayList([]const u8) = .empty;
        defer rm_docs.deinit(self.gpa);

        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--title")) {
                new_title = try self.flagVal(args, &i, "--title");
            } else if (std.mem.eql(u8, arg, "--body")) {
                // Removed, not deprecated: a hard parser error naming both
                // replacements is the only migration that repairs a call site
                // instead of annotating it.
                try self.write("trk: --body was REMOVED — a body edit must name its direction:\n" ++
                    "       --replace-body <s|->   overwrite the whole body (what --body used to do)\n" ++
                    "       --append-body  <s|->   add to it, keeping what is there\n");
                return error.UnknownFlag;
            } else if (std.mem.eql(u8, arg, "--replace-body") or std.mem.eql(u8, arg, "--append-body")) {
                if (body_text != null) {
                    try self.print("trk: {s} and {s}: pick one direction per edit\n", .{ body_flag, arg });
                    return error.UsageError;
                }
                body_flag = arg;
                body_append = std.mem.eql(u8, arg, "--append-body");
                const b = try self.bodyArg(arg, try self.flagVal(args, &i, arg));
                body_text = b.text;
                body_owned = b.owned;
            } else if (std.mem.eql(u8, arg, "--add-doc")) {
                try add_docs.append(self.gpa, try self.flagVal(args, &i, "--add-doc"));
            } else if (std.mem.eql(u8, arg, "--rm-doc")) {
                try rm_docs.append(self.gpa, try self.flagVal(args, &i, "--rm-doc"));
            } else if (std.mem.eql(u8, arg, "--add-tag")) {
                try add_tags.append(self.gpa, try self.tagVal(args, &i, "--add-tag"));
            } else if (std.mem.eql(u8, arg, "--rm-tag")) {
                try rm_tags.append(self.gpa, try self.flagVal(args, &i, "--rm-tag"));
            } else if (std.mem.eql(u8, arg, "--priority")) {
                priority = try self.parseI32(try self.flagVal(args, &i, "--priority"));
            } else {
                return self.unknownFlag(arg);
            }
        }

        // At least one flag required.
        if (new_title == null and body_text == null and priority == null and
            add_tags.items.len == 0 and rm_tags.items.len == 0 and
            add_docs.items.len == 0 and rm_docs.items.len == 0)
        {
            try self.write("trk: edit needs at least one flag (--title / --replace-body / --append-body / " ++
                "--add-tag / --rm-tag / --add-doc / --rm-doc / --priority)\n");
            return error.UsageError;
        }

        if (new_title) |nt| try self.refuseLineBreak("edit", "title", nt);

        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);

        if (new_title) |nt| {
            try self.store.append(.{ .setTitle = .{ .id = id, .title = nt } });
            try self.print("{s}: title -> {s}\n", .{ sid, nt });
        }
        if (body_text) |nb| try self.applyBodyEdit(id, sid, nb, body_append);
        for (add_tags.items) |tg| {
            try self.store.append(.{ .tag = .{ .id = id, .tag = tg } });
            try self.print("{s}: +#{s}\n", .{ sid, tg });
            try self.warnDeprecatedArcTag(id, tg);
        }
        for (rm_tags.items) |tg| {
            try self.store.append(.{ .untag = .{ .id = id, .tag = tg } });
            try self.print("{s}: -#{s}\n", .{ sid, tg });
        }
        if (priority) |p| {
            try self.store.append(.{ .setPriority = .{ .id = id, .priority = p } });
            try self.print("{s}: priority -> {d}\n", .{ sid, p });
        }
        for (add_docs.items) |d| {
            const ref = splitDocRef(d);
            try self.store.append(.{ .docref = .{ .id = id, .doc_id = ref.doc_id, .section_id = ref.section_id } });
            try self.print("{s}: +doc {s}\n", .{ sid, d });
        }
        for (rm_docs.items) |d| {
            // A `#section` suffix is accepted and IGNORED, so the flag round-trips
            // whatever `--add-doc` was given: one undocref clears every section
            // ref to that doc (see model.Op.undocref). Reported by doc id so the
            // output never claims a narrower removal than happened.
            const ref = splitDocRef(d);
            const had = self.taskHasDocRef(id, ref.doc_id);
            try self.store.append(.{ .undocref = .{ .id = id, .doc_id = ref.doc_id } });
            if (had) {
                try self.print("{s}: -doc {s}\n", .{ sid, ref.doc_id });
            } else {
                // Idempotent like --rm-tag, but say so: a silent success on a
                // typo'd doc id reads as "removed" when nothing was.
                try self.print("{s}: -doc {s} (no such ref; no-op)\n", .{ sid, ref.doc_id });
            }
        }
    }

    // ----------------------------------------------------------- decision

    /// `trk decision "<question>" [--from <id>] [--blocks <id> ...] [--in <arc>]
    /// [--tag <t> ...] [--body <s>]` — raise a fork as its own node
    /// (01M2VFV83).
    ///
    /// This is the authoring-time capture the whole mechanism rests on. A fork
    /// used to be a string in a body plus a tag, so intent was destroyed the
    /// moment it was written and every downstream mechanism was left grepping
    /// prose for it. Said here, once, it is structure.
    ///
    /// The two relations are SEPARATE because they are different facts:
    ///   * `--from <id>`   — provenance. This task raised it. No scheduling
    ///                       effect whatsoever.
    ///   * `--blocks <id>` — an ordinary `dep`: that task needs this ruling.
    /// A fork noticed while doing T usually does NOT stop T, so non-blocking is
    /// the default and `--blocks` is opt-in. `--blocks` names the task that
    /// WAITS, so the edge direction is stated as an effect rather than as two
    /// interchangeable endpoints — the same hazard that made the bare
    /// `trk dep A B` form a hard error.
    fn cmdDecision(self: *Cli, args: []const []const u8) Error!void {
        if (args.len == 0) {
            try self.write("trk: decision needs a \"<question>\"\n");
            return error.MissingArgument;
        }
        var question: ?[]const u8 = null;
        var body: []const u8 = "";
        var body_seen = false;
        var body_owned = false;
        defer if (body_owned) self.gpa.free(body);
        var from_arg: ?[]const u8 = null;
        var in_arc: ?[]const u8 = null;
        var seq: i32 = 0;
        var seq_given = false;
        var verbose = false;
        var blocks: std.ArrayList([]const u8) = .empty;
        defer blocks.deinit(self.gpa);
        var tags: std.ArrayList([]const u8) = .empty;
        defer tags.deinit(self.gpa);

        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (arg.len == 0 or arg[0] != '-') {
                if (question != null) {
                    try self.print(
                        "trk: decision takes exactly one positional (the question) — '{s}' is a second one. " ++
                            "Quote the whole question as ONE argument (trk decision --help)\n",
                        .{arg},
                    );
                    return error.UsageError;
                }
                question = arg;
            } else if (std.mem.eql(u8, arg, "--from")) {
                from_arg = try self.flagVal(args, &i, "--from");
            } else if (std.mem.eql(u8, arg, "--blocks")) {
                try blocks.append(self.gpa, try self.flagVal(args, &i, "--blocks"));
            } else if (std.mem.eql(u8, arg, "--in")) {
                in_arc = try self.flagVal(args, &i, "--in");
            } else if (std.mem.eql(u8, arg, "--seq")) {
                seq = try self.parseI32(try self.flagVal(args, &i, "--seq"));
                seq_given = true;
            } else if (std.mem.eql(u8, arg, "--tag")) {
                try tags.append(self.gpa, try self.tagVal(args, &i, "--tag"));
            } else if (std.mem.eql(u8, arg, "--body")) {
                if (body_seen) {
                    try self.write("trk: decision: --body given twice — pass the body once\n");
                    return error.UsageError;
                }
                body_seen = true;
                const b = try self.bodyArg("--body", try self.flagVal(args, &i, "--body"));
                body = b.text;
                body_owned = b.owned;
            } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
                verbose = true;
            } else {
                return self.unknownFlag(arg);
            }
        }

        const the_question = question orelse {
            try self.write("trk: decision needs a \"<question>\" — every other argument here is a flag.\n");
            return error.MissingArgument;
        };
        if (isBlank(the_question)) {
            try self.write("trk: decision: the question is blank\n");
            return error.UsageError;
        }
        try self.refuseLineBreak("decision", "question", the_question);
        if (seq_given and in_arc == null) {
            try self.write("trk: decision: --seq orders a decision within an arc and needs --in <arc>; without it the value would be dropped\n");
            return error.UsageError;
        }

        // Resolve every referenced id BEFORE minting, so a bad --from/--blocks/
        // --in fails without leaving a half-built decision in the log — the same
        // rule `add` follows.
        const from_id: ?Ulid = if (from_arg) |f| try self.resolve(f) else null;
        const arc_id: ?Ulid = if (in_arc) |a| try self.resolve(a) else null;
        if (arc_id) |a| {
            if (!self.store.isArc(a)) {
                var ab: [ulid.len]u8 = undefined;
                const as = try self.shortId(a, &ab);
                try self.print(
                    "trk: refusing: {s} is not a declared arc — declare it first with `trk arc {s}`, then retry\n",
                    .{ as, as },
                );
                return error.UndeclaredArc;
            }
        }
        const blocked = try self.gpa.alloc(Ulid, blocks.items.len);
        defer self.gpa.free(blocked);
        for (blocks.items, 0..) |b, bi| blocked[bi] = try self.resolve(b);

        const id = ulid.mint(self.io);
        // Freeze the short id before `id` is in the store, so the collision
        // check runs against the pre-add id set (mintShortId's contract).
        var sb: [ulid.len]u8 = undefined;
        const short = try self.mintShortId(id, &sb);
        const tag_slice = try self.gpa.alloc([]const u8, tags.items.len);
        defer self.gpa.free(tag_slice);
        for (tags.items, 0..) |tg, ti| tag_slice[ti] = tg;

        var evs: std.ArrayList(model.Event) = .empty;
        defer evs.deinit(self.gpa);
        try evs.append(self.gpa, .{ .add = .{
            .id = id,
            .title = the_question,
            .body = body,
            .tags = tag_slice,
            .short = short,
        } });
        try evs.append(self.gpa, .{ .decisionDeclare = .{ .id = id, .declared = true } });
        if (from_id) |f| try evs.append(self.gpa, .{ .raises = .{ .task = f, .decision = id } });
        if (arc_id) |a| try evs.append(self.gpa, .{ .in = .{ .task = id, .arc = a, .seq = seq } });
        for (blocked) |b| try evs.append(self.gpa, .{ .dep = .{ .from = b, .to = id } });
        try self.appendBatch(evs.items);

        var idb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &idb);
        if (verbose) {
            try self.print("raised decision {s} ({s})\n", .{ sid, &id.text });
            if (from_id) |f| {
                var fb: [ulid.len]u8 = undefined;
                try self.print("  raised by {s}\n", .{try self.shortId(f, &fb)});
            }
            for (blocked) |b| {
                var bb: [ulid.len]u8 = undefined;
                try self.print("  blocks {s}\n", .{try self.shortId(b, &bb)});
            }
        } else {
            // Scriptable, exactly like `add`: stdout is the id and nothing else.
            try self.print("{s}\n", .{&id.text});
        }
        if (blocked.len == 0) {
            try self.warn.print(
                self.gpa,
                "trk: note: {s} blocks nothing — it will not hold any task back. " ++
                    "If work is waiting on this ruling, say so: `trk decision ... --blocks <id>`.\n",
                .{sid},
            );
        }
    }

    /// `trk rule <id> <ruling text|->` — record the ruling and CLOSE the
    /// decision, atomically (01M2VFV83).
    ///
    /// Resolution is STATE; declaration is nature and is never touched here.
    /// That split is what makes the blocking `dep` release on the ruling with no
    /// second command: `done` satisfies a prereq, so every task that was waiting
    /// on this fork becomes eligible the moment it is answered. The earlier
    /// tag-based shape appended the ruling and untagged WITHOUT closing, which
    /// under `dep`-based blocking would leave the work blocked pending a
    /// separate, forgettable `trk state <id> done` — the exact failure `rule`
    /// exists to eliminate — and would leave the answered question sitting in
    /// `next` as work to go build.
    ///
    /// REFUSES on anything that is not a declared decision. The direct analogue
    /// of the old "refuses on a task not currently carrying the tag": `rule` is
    /// the resolver for decisions, and using it on ordinary work would close
    /// that work on the strength of a note.
    fn cmdRule(self: *Cli, args: []const []const u8) Error!void {
        var pos: [2][]const u8 = undefined;
        var npos: usize = 0;
        var extra: usize = 0;
        var by: ?[]const u8 = null;
        var stamp = false;
        var cite_args: std.ArrayList([]const u8) = .empty;
        defer cite_args.deinit(self.gpa);
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--stamp")) {
                stamp = true;
            } else if (std.mem.eql(u8, args[i], "--by")) {
                by = try self.flagVal(args, &i, "--by");
            } else if (std.mem.eql(u8, args[i], "--cites")) {
                try cite_args.append(self.gpa, try self.flagVal(args, &i, "--cites"));
            } else if (args[i].len > 0 and args[i][0] == '-' and !std.mem.eql(u8, args[i], "-")) {
                // A misspelled flag (`--stmap`) must not become the ruling
                // text and close the decision; a bare `-` is the stdin form.
                return self.unknownFlag(args[i]);
            } else if (npos < 2) {
                pos[npos] = args[i];
                npos += 1;
            } else {
                extra += 1;
            }
        }
        if (stamp) {
            if (npos != 1 or extra != 0) {
                try self.write("trk: usage: trk rule --stamp <id> --by scott|rec-bot [--cites <id|doc#section>]...\n" ++
                    "  --stamp takes no ruling text: it records `by` on an already-ruled decision.\n");
                return error.UsageError;
            }
            if (by == null) {
                try self.write("trk: --stamp needs --by scott|rec-bot\n");
                return error.UsageError;
            }
        } else if (npos < 2) {
            try self.write("trk: usage: trk rule <id> <ruling text|-> [--by scott|rec-bot] [--cites <id|doc#section>]...\n" ++
                "  Appends <ruling text> to the decision's body and closes it, atomically.\n");
            return error.MissingArgument;
        }
        // Only `--stamp` may name a COMPACTED decision (01M8NV484); every other
        // form of `rule` needs a live one, and `resolve` refuses as before.
        var compacted: ?*const tracker.store.Tombstone = null;
        var id: Ulid = undefined;
        if (stamp) {
            switch (try self.resolveOrCompacted(pos[0])) {
                .live => |u| id = u,
                .compacted => |tb| {
                    compacted = tb;
                    id = tb.id;
                },
            }
        } else id = try self.resolve(pos[0]);
        if (extra > 0) {
            try self.print("trk: rule takes exactly one ruling-text argument, got {d} extra\n", .{extra});
            return error.UsageError;
        }

        // Provenance flags are validated BEFORE any write, so a refusal leaves
        // the decision untouched and open.
        if (by) |b| {
            const ruler = model.Ruler.fromToken(b) orelse {
                try self.print("trk: --by must be `{s}` or `{s}`, got '{s}'\n", .{ model.Ruler.scott.token(), model.Ruler.rec_bot.token(), b });
                return error.UsageError;
            };
            const is_bot = ruler == .rec_bot;
            if (is_bot and cite_args.items.len == 0) {
                try self.write("trk: --by rec-bot needs at least one --cites <id|doc#section> — " ++
                    "a closure by citation with nothing cited has no path back to Scott\n");
                return error.UsageError;
            }
            if (!is_bot and cite_args.items.len != 0) {
                try self.write("trk: --cites belongs to --by rec-bot; a `scott` ruling is the leaf and cites nothing\n");
                return error.UsageError;
            }
        } else if (cite_args.items.len != 0) {
            try self.write("trk: --cites needs --by rec-bot\n");
            return error.UsageError;
        }
        var cites: std.ArrayList([]const u8) = .empty;
        defer {
            for (cites.items) |c| self.gpa.free(c);
            cites.deinit(self.gpa);
        }
        for (cite_args.items) |c| {
            if (tracker.store.Store.isDocCite(c)) {
                try cites.append(self.gpa, try self.gpa.dupe(u8, c));
                continue;
            }
            const mark = self.out.items.len;
            const cid = switch (self.resolveOrCompacted(c) catch |e| {
                if (e != error.NoSuchId) return e;
                self.out.shrinkRetainingCapacity(mark);
                try self.print("trk: --cites {s} names no task, live or compacted - nothing to cite\n", .{c});
                return error.UsageError;
            }) {
                .live => |u| u,
                .compacted => |tb| {
                    // A compacted id is citable when its tombstone shows a
                    // RULED decision (01M5V39A5); each refusal names its reason.
                    if (tb.decision == .unknown) {
                        try self.print("trk: --cites {s}: decision status unknown (record predates the field); " ++
                            "run `trk tombstones --rebuild` first\n", .{c});
                        return error.UsageError;
                    }
                    if (!tb.isRuledDecision()) {
                        const what: []const u8 = if (!tb.isDecision())
                            "was not a declared decision"
                        else if (tb.reason.is(.dropped))
                            "was a decision DROPPED unruled"
                        else
                            "has no recorded ruled end state";
                        try self.print("trk: --cites {s} names a compacted task that {s} - a rec-bot closure " ++
                            "can only rest on a ruling (or a doc#section citation)\n", .{ c, what });
                        return error.UsageError;
                    }
                    try cites.append(self.gpa, try self.gpa.dupe(u8, &tb.id.text));
                    continue;
                },
            };
            const ct = self.store.get(cid).?;
            if (!self.store.isDecision(cid) or (ct.state != .done and ct.state != .archived)) {
                var cb: [ulid.len]u8 = undefined;
                try self.print("trk: --cites {s} is not a RULED decision — a rec-bot closure can only rest on " ++
                    "a ruling (or a doc#section citation)\n", .{try self.shortId(cid, &cb)});
                return error.UsageError;
            }
            try cites.append(self.gpa, try self.gpa.dupe(u8, &cid.text));
        }

        var sb: [ulid.len]u8 = undefined;
        const sid = try self.shortId(id, &sb);

        if (compacted) |tb| {
            // The compacted record is read-only EXCEPT for this: one amend line
            // carrying the provenance it never had (`Store.appendTombstoneAmend`).
            if (tb.decision == .unknown) {
                try self.print("trk: {s}: decision status unknown (record predates the field); " ++
                    "run `trk tombstones --rebuild` first\n", .{sid});
                return error.UsageError;
            }
            if (!tb.isDecision()) {
                try self.print("trk: {s} is a compacted task that was not a declared decision - nothing to stamp\n", .{sid});
                return error.UsageError;
            }
            if (!tb.isRuledDecision()) {
                try self.print("trk: {s} is a compacted decision that ended {s}, not ruled - nothing to stamp\n", .{ sid, tb.reason.token() });
                return error.UsageError;
            }
            if (tb.ruled_by) |old| {
                try self.print("trk: {s} already records by={s} - a recorded `by` is never rewritten\n", .{ sid, old });
                return error.UsageError;
            }
            var sub = self.dir.openDir(self.io, tracker.store.tracker_subdir, .{}) catch |e| {
                try self.print("trk: cannot open .tracker/: {s}\n", .{@errorName(e)});
                return e;
            };
            defer sub.close(self.io);
            // The append reloads the tombstone index under its lock, which
            // invalidates `tb`: keep the id, and look the record up again.
            const tid = tb.id;
            self.store.appendTombstoneAmend(sub, .{
                .id = tid,
                .ruled_by = by.?,
                .cites = cites.items,
                .ts = Io.Timestamp.now(self.io, .real).toMilliseconds(),
            }) catch |e| switch (e) {
                error.AlreadyRuled => {
                    const now_by = switch (self.store.lookupTombstone(&tid.text)) {
                        .one => |t| t.ruled_by orelse "",
                        else => "",
                    };
                    try self.print("trk: {s} already records by={s} - a recorded `by` is never rewritten\n", .{ sid, now_by });
                    return error.UsageError;
                },
                else => return e,
            };
            try self.print("{s}: compacted record stamped by {s}\n", .{ sid, by.? });
            return;
        }

        if (stamp) {
            // Backfill: a ruling made before `--by` existed can never acquire
            // it any other way. Writes `setRuling` ONLY; body and state stay
            // exactly as they were.
            if (!self.store.isDecision(id)) {
                try self.print("trk: {s} is not a decision - nothing to stamp\n", .{sid});
                return error.UsageError;
            }
            const st = self.store.get(id).?;
            if (st.state != .done and st.state != .archived) {
                try self.print("trk: {s} is {s}, not ruled - `--stamp` records who ruled an ALREADY-ruled decision; " ++
                    "rule it with `--by` instead\n", .{ sid, st.state.toString() });
                return error.UsageError;
            }
            if (st.ruled_by) |old| {
                try self.print("trk: {s} already records by={s} - a recorded `by` is never rewritten\n", .{ sid, old });
                return error.UsageError;
            }
            try self.store.append(.{ .setRuling = .{ .id = id, .by = by.?, .cites = cites.items } });
            try self.print("{s}: stamped by {s}\n", .{ sid, by.? });
            return;
        }

        const b = try self.bodyArg("rule", pos[1]);
        defer if (b.owned) self.gpa.free(b.text);

        if (!self.store.isDecision(id)) {
            try self.print(
                "trk: {s} is not a decision — `rule` records the answer to a fork and closes it. " ++
                    "To raise one, `trk decision \"<question>\" --from {s}`; to add a note to ordinary " ++
                    "work, `trk edit {s} --append-body`.\n",
                .{ sid, sid, sid },
            );
            return error.UsageError;
        }

        const t = self.store.get(id).?; // resolve() already proved it exists
        if (t.state.satisfiesPrereq()) {
            try self.print(
                "trk: {s} is already {s} — it has been ruled. `trk show {s}` for the ruling; " ++
                    "`trk edit {s} --append-body` to add to it.\n",
                .{ sid, t.state.toString(), sid, sid },
            );
            return error.UsageError;
        }

        try self.applyBodyEdit(id, sid, b.text, true);
        if (by) |who| try self.store.append(.{ .setRuling = .{ .id = id, .by = who, .cites = cites.items } });
        try self.store.append(.{ .setState = .{ .id = id, .state = .done } });
        if (by) |who| {
            try self.print("{s}: ruled and closed (by {s})\n", .{ sid, who });
        } else {
            try self.print("{s}: ruled and closed\n", .{sid});
        }

        // Name what the ruling just released. The whole point of blocking on a
        // decision is that answering it unblocks the work, and an agent that
        // cannot see which work moved has to go looking for it.
        const freed = try self.store.reverseDeps(self.gpa, id);
        defer self.gpa.free(freed);
        if (freed.len != 0) {
            try self.print("  unblocks {d} task(s):\n", .{freed.len});
            for (freed) |f| {
                var fb: [ulid.len]u8 = undefined;
                try self.print("    {s}  {s}\n", .{ try self.shortId(f, &fb), self.store.get(f).?.title });
            }
        }
    }

    /// True iff `id` currently carries any docref to `doc_id` (section or not).
    fn taskHasDocRef(self: *Cli, id: Ulid, doc_id: []const u8) bool {
        const t = self.store.get(id) orelse return false;
        for (t.docrefs.items) |dr| {
            if (std.mem.eql(u8, dr.doc_id, doc_id)) return true;
        }
        return false;
    }

    /// Write a body edit, replace or append. The APPEND half is the reason this
    /// lives in trk at all: the current body is the fold of `snapshot.jsonl` and
    /// every `setBody` in `log.jsonl`, so a body last written before the most
    /// recent `compact` lives ONLY in the snapshot. An external read-modify-write
    /// helper that scans just the log sees an empty body and truncates the task
    /// (task 01M0QJ8K4 — measured, twice in one session). Only the tool can read
    /// its own state correctly.
    fn applyBodyEdit(self: *Cli, id: Ulid, sid: []const u8, text: []const u8, append: bool) Error!void {
        const current = if (self.store.get(id)) |t| t.body else "";

        if (!append) {
            // Byte-identical REPLACE warning, deliberately scoped to this
            // direction only. The 2026-08-21 case was a hand-built "append"
            // that overwrote with the same bytes: the write succeeded, added
            // nothing, and the silence let the task be re-worked twice. An
            // append that happens to be a no-op is a different, far less
            // interesting event, so warning there would be noise.
            if (std.mem.eql(u8, current, text)) {
                try self.warn.print(
                    self.gpa,
                    "trk: warning: {s}: --replace-body wrote a BYTE-IDENTICAL body — nothing changed. " ++
                        "If you meant to add to it, use --append-body.\n",
                    .{sid},
                );
            }
            try self.store.append(.{ .setBody = .{ .id = id, .body = text } });
            try self.print("{s}: body replaced ({d} bytes)\n", .{ sid, text.len });
            return;
        }

        // Append: the DELTA, never a recomputed whole body (01M32AHNQ). A
        // `setBody` of current+text is last-writer-wins, so two worktrees
        // appending from the same base each overwrite the other once merged;
        // `appendBody` commutes, and the fold owns the separator
        // (`tracker.store.appendedBody`).
        try self.store.append(.{ .appendBody = .{ .id = id, .text = text } });
        const now = if (self.store.get(id)) |t| t.body.len else 0;
        try self.print("{s}: body appended (+{d} bytes, now {d})\n", .{ sid, text.len, now });
    }

    // ----------------------------------------------------------- log

    /// Every wire op name, for `log --op`'s near-miss suggestion.
    const op_names = blk: {
        const names = @typeInfo(model.Op).@"enum".field_names;
        var a: [names.len][]const u8 = undefined;
        for (names, 0..) |n, k| a[k] = n;
        break :blk a;
    };

    /// `trk log [<id>] [--limit <n>]` — event history, newest-last.
    fn cmdLog(self: *Cli, args: []const []const u8) Error!void {
        var id_filter: ?[]const u8 = null;
        var limit: ?usize = null;
        var since: ?i64 = null;
        var ops: std.ArrayList(model.Op) = .empty;
        defer ops.deinit(self.gpa);
        var json = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--limit")) {
                limit = try self.parseUsize(try self.flagVal(args, &i, "--limit"));
            } else if (std.mem.eql(u8, arg, "--since")) {
                const v = try self.flagVal(args, &i, "--since");
                since = parseTimeArg(v) orelse {
                    try self.print("trk: --since '{s}' is neither epoch milliseconds nor a valid YYYY-MM-DD[THH:MM:SS[Z]]\n", .{v});
                    return error.UsageError;
                };
            } else if (std.mem.eql(u8, arg, "--op")) {
                const v = try self.flagVal(args, &i, "--op");
                const op = std.meta.stringToEnum(model.Op, v) orelse {
                    try self.print("trk: --op '{s}' is not an event op", .{v});
                    if (nearestFlag(&op_names, v)) |near| {
                        try self.print(" — did you mean '{s}'?\n", .{near});
                    } else {
                        try self.write("; valid ops:");
                        for (op_names) |n| try self.print(" {s}", .{n});
                        try self.write("\n");
                    }
                    return error.UsageError;
                };
                try ops.append(self.gpa, op);
            } else if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, arg, "--")) {
                return self.unknownFlag(arg);
            } else {
                // Positional: the id filter.
                if (id_filter != null) {
                    try self.write("trk: log takes at most one <id> positional argument\n");
                    return error.UsageError;
                }
                id_filter = arg;
            }
        }

        // Resolve the id filter if given (will error cleanly on NoSuchId).
        const filter_id: ?Ulid = if (id_filter) |s| try self.resolve(s) else null;

        const entries = try self.store.readLogEntries(self.gpa);
        defer {
            for (entries) |e| self.gpa.free(e.summary);
            self.gpa.free(entries);
        }

        // Filter by task id.
        var filtered: std.ArrayList(tracker.Store.LogEntry) = .empty;
        defer filtered.deinit(self.gpa);
        var untimed: usize = 0;
        for (entries) |e| {
            if (ops.items.len != 0 and std.mem.findScalar(model.Op, ops.items, e.op) == null) continue;
            if (filter_id) |fid| {
                const matches = e.task_id != null and e.task_id.?.eql(fid);
                if (!matches) continue;
            }
            if (since) |t| {
                if (e.ts == 0) {
                    untimed += 1;
                    continue;
                }
                if (e.ts < t) continue;
            }
            try filtered.append(self.gpa, e);
        }

        if (untimed != 0) {
            try self.warn.print(self.gpa, "trk: log: {d} snapshot/legacy event(s) carry no timestamp and were excluded; history before the last compact is in git\n", .{untimed});
        }

        // Apply limit (take last N = most-recent-last view with tail truncation).
        var start: usize = 0;
        if (limit) |lim| {
            if (filtered.items.len > lim) start = filtered.items.len - lim;
        }
        const to_print = filtered.items[start..];

        if (json) {
            try self.write("[");
            for (to_print, 0..) |e, n| {
                if (n != 0) try self.write(",");
                try self.print("{{\"ts\":{d},\"op\":\"{s}\",\"task_id\":", .{ e.ts, @tagName(e.op) });
                if (e.task_id) |tid| try self.print("\"{s}\"", .{&tid.text}) else try self.write("null");
                try self.write(",\"summary\":");
                try self.writeJsonString(e.summary);
                try self.write("}");
            }
            try self.write("]\n");
            return;
        }

        if (to_print.len == 0) {
            try self.write("(no events)\n");
            return;
        }

        for (to_print) |e| {
            var ts_buf: [32]u8 = undefined;
            const ts_str = fmtTs(e.ts, &ts_buf);
            try self.print("{s}  {s}  {s}\n", .{ ts_str, @tagName(e.op), e.summary });
        }
    }

    // ----------------------------------------------------------- version

    /// `trk version [--json]` — the build's identity plus the CLI's own surface,
    /// so a caller can test for a feature instead of guessing from an
    /// unknown-flag error. `verbs`/`flags` are emitted from `verbs` itself (the
    /// same `Verb.flags` the near-miss suggestion reads), so they cannot drift.
    /// Store-free: main.zig answers it before any store loads (`writeVersion`).
    fn cmdVersion(self: *Cli, args: []const []const u8) Error!void {
        var json = false;
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return self.unknownFlag(arg);
            } else {
                try self.write("trk: usage: trk version [--json]\n");
                return error.UsageError;
            }
        }
        try writeVersion(self.gpa, self.out, json);
    }

    /// The body of `trk version`, free of any `Cli`/store so main.zig can call it
    /// outside a store. Commit and `committed` come from build.zig's `build_options`
    /// ("unknown" when git was unavailable at build time).
    pub fn writeVersion(gpa: std.mem.Allocator, out: *std.ArrayList(u8), json: bool) Error!void {
        const bo = @import("build_options");
        if (!json) {
            try out.print(gpa, "trk {s} (committed {s})\nverbs:", .{ bo.commit, bo.committed });
            for (verbs) |v| try out.print(gpa, " {s}", .{v.name});
            try out.append(gpa, '\n');
            return;
        }
        try out.print(gpa, "{{\"commit\":\"{s}\",\"committed\":\"{s}\",\"verbs\":[", .{ bo.commit, bo.committed });
        for (verbs, 0..) |v, i| {
            if (i != 0) try out.append(gpa, ',');
            try out.print(gpa, "\"{s}\"", .{v.name});
        }
        try out.appendSlice(gpa, "],\"flags\":{");
        for (verbs, 0..) |v, i| {
            if (i != 0) try out.append(gpa, ',');
            try out.print(gpa, "\"{s}\":[", .{v.name});
            for (v.flags, 0..) |f, j| {
                if (j != 0) try out.append(gpa, ',');
                try out.print(gpa, "\"{s}\"", .{f});
            }
            try out.append(gpa, ']');
        }
        try out.appendSlice(gpa, "},\"subcommands\":{");
        var first = true;
        for (verbs) |v| {
            if (v.subcommands.len == 0) continue;
            if (!first) try out.append(gpa, ',');
            first = false;
            try out.print(gpa, "\"{s}\":[", .{v.name});
            for (v.subcommands, 0..) |sc, j| {
                if (j != 0) try out.append(gpa, ',');
                try out.print(gpa, "\"{s}\"", .{sc});
            }
            try out.append(gpa, ']');
        }
        try out.appendSlice(gpa, "}}\n");
    }

    // ----------------------------------------------------------- stale

    /// `trk stale` — cross-reference: which currently-`open` tasks have their
    /// id cited in a LANDED commit message, but were never closed? The
    /// evidence for the dominant rot found in the 2026-07-30 reconciliation:
    /// not "the work landed under a different id" (a minority case) but
    /// simply that the implementing commit NAMED the id and nobody ran `trk
    /// state done` — the evidence was sitting in `git log` the whole time.
    ///
    /// Scans ONE `git log --no-decorate` pass (NUL-separated sha, abbrev, subject,
    /// body) over the CURRENT branch's ancestry, DELIBERATELY
    /// not `--all`: `--all` walks every ref, including a parallel fan-out's
    /// unmerged worktree branches, and a hit there is not proof the work is at
    /// HEAD (a commit can cite an id from a branch nobody has merged) — see
    /// the `git log --all --grep` false-positive finding. `--stale` wants only
    /// LANDED evidence. Runs `git` with cwd set to the store root (the repo
    /// that houses `.tracker/`, which may differ from where `trk` itself
    /// lives — `main.zig`'s `discover.findRoot` already resolved `self.dir`
    /// to exactly that repo).
    ///
    /// Matches by exact TOKEN (a maximal run of ASCII alphanumerics), not raw
    /// substring: each commit's subject and body are scanned (text lists tasks
    /// cited in a subject; --json lists subject-or-body, tagged `in_subject`), each token is looked up
    /// against an index of every open task's full id AND its displayed short
    /// id. Token (not substring) matching means a short id can never
    /// accidentally match as part of some longer, unrelated token.
    ///
    /// `submitted` tasks are deliberately EXCLUDED from the report: a
    /// submission already IS the self-reported "this commit completes it"
    /// signal this verb exists to surface for a task that never got one —
    /// flagging it again would just be noise on an item that is already in
    /// the awaiting-verification queue (`trk list --state submitted`). See
    /// `State.submitted`.
    ///
    /// Leased (`claimed`) tasks are INCLUDED. A lane's commits reach this
    /// branch's ancestry only when the lane merges, and its `submitted` line
    /// merges with them — so a landed citation on a task still leased means
    /// the lane merged without submitting, or wrote the pre-rename `claimed`
    /// to mean completion. Either way the task is stranded out of both `next`
    /// and the verification queue, which is exactly this report's rot.
    fn cmdStale(self: *Cli, args: []const []const u8) Error!void {
        var json = false;
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, arg, "--")) {
                return self.unknownFlag(arg);
            } else {
                try self.write("trk: usage: trk stale [--json]\n");
                return error.UsageError;
            }
        }

        // ONE pass, NUL-separated (git cannot store a NUL in a message), with
        // decoration off so a ref name like `fix-<short>` can never read as a
        // citation: %H full sha, %h abbreviated, %s subject, %b body.
        const result = std.process.run(self.gpa, self.io, .{
            .argv = &.{ "git", "log", "--no-decorate", "--format=%H%x00%h%x00%s%x00%b%x00" },
            .cwd = .{ .dir = self.dir },
        }) catch |e| {
            try self.print(
                "trk: stale: failed to run 'git log': {s} (is the store root a git repo, and is git on PATH?)\n",
                .{@errorName(e)},
            );
            return error.GitLogFailed;
        };
        defer self.gpa.free(result.stdout);
        defer self.gpa.free(result.stderr);
        const exited_ok = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_ok) {
            try self.print("trk: stale: 'git log' failed: {s}\n", .{std.mem.trimEnd(u8, result.stderr, " \t\r\n")});
            return error.GitLogFailed;
        }

        // Citation index: every OPEN/claimed task's full id + its currently-
        // displayed short id -> the task id. gpa-owned keys.
        var index = std.StringHashMapUnmanaged(Ulid){};
        defer {
            var it = index.keyIterator();
            while (it.next()) |k| self.gpa.free(k.*);
            index.deinit(self.gpa);
        }
        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);
        for (ids) |id| {
            const t = self.store.get(id).?;
            if (t.state != .open and t.state != .claimed) continue; // submitted/done/blocked/dropped/archived: not this report's concern
            try index.put(self.gpa, try self.gpa.dupe(u8, id.slice()), id);
            var sb: [ulid.len]u8 = undefined;
            const sid = try self.shortId(id, &sb);
            if (!std.mem.eql(u8, sid, id.slice())) {
                try index.put(self.gpa, try self.gpa.dupe(u8, sid), id);
            }
        }

        const Commit = struct { sha: []const u8, abbrev: []const u8, subject: []const u8, in_subject: bool };
        var per_task = std.AutoHashMapUnmanaged([ulid.len]u8, std.ArrayList(Commit)){};
        defer {
            var it = per_task.valueIterator();
            while (it.next()) |v| v.deinit(self.gpa);
            per_task.deinit(self.gpa);
        }

        // Newest first, as git emits. A commit is listed once per task: the
        // subject is scanned first, so a task named in both is in_subject.
        var fields = std.mem.splitScalar(u8, result.stdout, 0);
        while (true) {
            const sha_raw = fields.next() orelse break;
            const abbrev = fields.next() orelse break;
            const subject = fields.next() orelse break;
            const body = fields.next() orelse break;
            const sha = std.mem.trimStart(u8, sha_raw, "\r\n");
            if (sha.len == 0) continue;
            var seen: std.ArrayList(Ulid) = .empty;
            defer seen.deinit(self.gpa);
            inline for (.{ subject, body }, .{ true, false }) |text, in_subj| {
                var tok_start: ?usize = null;
                var ci: usize = 0;
                while (ci <= text.len) : (ci += 1) {
                    const is_alnum = ci < text.len and std.ascii.isAlphanumeric(text[ci]);
                    if (is_alnum) {
                        if (tok_start == null) tok_start = ci;
                    } else if (tok_start) |s0| {
                        if (index.get(text[s0..ci])) |task_id| {
                            var dup = false;
                            for (seen.items) |u| {
                                if (u.eql(task_id)) dup = true;
                            }
                            if (!dup) {
                                try seen.append(self.gpa, task_id);
                                const gop = try per_task.getOrPut(self.gpa, task_id.text);
                                if (!gop.found_existing) gop.value_ptr.* = .empty;
                                try gop.value_ptr.append(self.gpa, .{ .sha = sha, .abbrev = abbrev, .subject = subject, .in_subject = in_subj });
                            }
                        }
                        tok_start = null;
                    }
                }
            }
        }

        // Deterministic report order. --json: every cited task; text: only the
        // tasks with at least one subject citation (the long-standing rule).
        var rows: std.ArrayList(Ulid) = .empty;
        defer rows.deinit(self.gpa);
        {
            var it = per_task.iterator();
            while (it.next()) |en| {
                var subj = false;
                for (en.value_ptr.items) |c| {
                    if (c.in_subject) subj = true;
                }
                if (json or subj) try rows.append(self.gpa, .{ .text = en.key_ptr.* });
            }
        }
        std.sort.pdq(Ulid, rows.items, {}, Ulid.lessThan);

        if (json) {
            try self.write("[");
            for (rows.items, 0..) |id, n| {
                const t = self.store.get(id).?;
                var sb: [ulid.len]u8 = undefined;
                const sid = try self.shortId(id, &sb);
                if (n != 0) try self.write(",");
                try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"state\":\"{s}\",\"commits\":[", .{ id.slice(), sid, t.state.toString() });
                for (per_task.get(id.text).?.items, 0..) |c, k| {
                    if (k != 0) try self.write(",");
                    try self.print("{{\"sha\":\"{s}\",\"subject\":", .{c.sha});
                    try self.writeJsonString(c.subject);
                    try self.print(",\"in_subject\":{s}}}", .{if (c.in_subject) "true" else "false"});
                }
                try self.write("]}");
            }
            try self.write("]\n");
            return;
        }

        if (rows.items.len == 0) {
            try self.write("trk: stale: nothing — no open or claimed task is cited in a landed commit\n");
            return;
        }
        try self.print("trk: stale: {d} open or claimed task(s) cited in a landed commit but never closed:\n", .{rows.items.len});
        for (rows.items) |id| {
            const t = self.store.get(id).?;
            var sb: [ulid.len]u8 = undefined;
            const sid = try self.shortId(id, &sb);
            // Most recent subject citation.
            var line_c: Commit = undefined;
            for (per_task.get(id.text).?.items) |c| {
                if (c.in_subject) {
                    line_c = c;
                    break;
                }
            }
            try self.print("{s} {s}  {s}\n    cited in: {s} {s}\n", .{ self.markerFor(id, t.state), sid, t.title, line_c.abbrev, line_c.subject });
        }
    }

    /// Scan one append-log-shaped file (`.tracker/snapshot.jsonl` or
    /// `.tracker/log.jsonl`) for the two raw signals `stale-rulings` needs and
    /// nothing else: `ruled_ts[id]` = the ts of a decision's newest `setState ->
    /// done` (the exact moment `cmdRule` fires — see its doc comment), and
    /// `body_ts[id]` = the max ts of any `setBody` targeting that task. Both are
    /// read straight off `model.Event`'s own typed payload via `codec.decode` —
    /// never a scan of generated summary TEXT (`readLogEntries` collapses a
    /// `raises`/`setState` event into prose; this reads the payload itself, the
    /// same as `cmdTombstones`'s git-history scan does).
    fn scanRulingEvents(
        self: *Cli,
        ruled_ts: *std.AutoHashMapUnmanaged(Ulid, i64),
        body_ts: *std.AutoHashMapUnmanaged(Ulid, i64),
        wm: *std.AutoHashMapUnmanaged(Ulid, i64),
        exact: *std.AutoHashMapUnmanaged(Ulid, void),
    ) Error!void {
        // Through the store's reader, under the log's shared lock, as one
        // consistent snapshot+log pair: a plain read could tear against a
        // writer (a mandatory lock on Windows) or pair an old snapshot with a
        // compacted log.
        const pair = try self.store.readStoreBytes();
        defer if (pair.snap) |b| self.gpa.free(b);
        defer if (pair.log) |b| self.gpa.free(b);
        if (pair.snap) |b| try self.scanRulingBytes(b, true, ruled_ts, body_ts, wm, exact);
        if (pair.log) |b| try self.scanRulingBytes(b, false, ruled_ts, body_ts, wm, exact);
    }

    /// `compact` writes a task's state into the snapshot with the ts of the
    /// transition (`Task.state_ts`), and folds a raiser's body into its `add`.
    /// A snapshot `setState` ts of 0 (a snapshot older than that, or a legacy
    /// line) means UNKNOWN, not "ruled at the epoch" (it is left out of
    /// `ruled_ts`); the only time such a snapshot still knows is each `add`'s
    /// `wm` (the newest event ts it folded), collected into `wm` for the
    /// caller's fallback.
    fn scanRulingBytes(
        self: *Cli,
        bytes: []const u8,
        is_snapshot: bool,
        ruled_ts: *std.AutoHashMapUnmanaged(Ulid, i64),
        body_ts: *std.AutoHashMapUnmanaged(Ulid, i64),
        wm: *std.AutoHashMapUnmanaged(Ulid, i64),
        exact: *std.AutoHashMapUnmanaged(Ulid, void),
    ) Error!void {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const ev = codec.decode(self.gpa, trimmed) catch |e| {
                if (e == error.OutOfMemory) return e;
                continue;
            };
            defer codec.freeEvent(self.gpa, ev);
            switch (ev) {
                .add => |x| {
                    if (is_snapshot) {
                        if (x.wm > 0) try wm.put(self.gpa, x.id, x.wm);
                        // The exact time of the task's last body write, kept
                        // by `compact` (a bodyless task is exactly 0); its
                        // presence retires the `wm` bound.
                        if (x.body_ts > 0 or x.body.len == 0) {
                            try exact.put(self.gpa, x.id, {});
                            const cur = body_ts.get(x.id) orelse 0;
                            if (x.body_ts > cur) try body_ts.put(self.gpa, x.id, x.body_ts);
                        }
                    } else if (x.body.len != 0 and x.ts > 0) {
                        // A log add's own ts is its body time.
                        const cur = body_ts.get(x.id) orelse 0;
                        if (x.ts > cur) try body_ts.put(self.gpa, x.id, x.ts);
                    }
                },
                // Either body write reconciles a raiser: `--append-body` (and
                // `rule`) now land as `appendBody`.
                inline .setBody, .appendBody => |x| {
                    const cur = body_ts.get(x.id) orelse 0;
                    if (x.ts > cur) try body_ts.put(self.gpa, x.id, x.ts);
                },
                .setState => |x| {
                    // The NEWEST transition INTO `done` (the snapshot carries
                    // the last transition's ts, so a re-ruled decision must
                    // read the same before and after a compact). A later
                    // `archive` flips the SAME id to `archived`, which never
                    // overwrites the ruling moment.
                    if (x.state == .done and x.ts > 0) {
                        const cur = ruled_ts.get(x.id);
                        if (cur == null or x.ts > cur.?) try ruled_ts.put(self.gpa, x.id, x.ts);
                    }
                },
                else => {},
            }
        }
    }

    /// `trk stale-rulings [--json]` — see its help text for the full argument;
    /// in one line, a raiser is flagged unless its own most recent `setBody`
    /// postdates the ruling of a decision it `raises` (01M31D03S).
    fn cmdStaleRulings(self: *Cli, args: []const []const u8) Error!void {
        var json = false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (a.len > 0 and a[0] == '-') {
                return self.unknownFlag(a);
            } else {
                try self.write("trk: usage: trk stale-rulings [--json]\n");
                return error.UsageError;
            }
        }

        var ruled_ts = std.AutoHashMapUnmanaged(Ulid, i64){};
        defer ruled_ts.deinit(self.gpa);
        var body_ts = std.AutoHashMapUnmanaged(Ulid, i64){};
        defer body_ts.deinit(self.gpa);
        var wm = std.AutoHashMapUnmanaged(Ulid, i64){};
        defer wm.deinit(self.gpa);
        var exact = std.AutoHashMapUnmanaged(Ulid, void){};
        defer exact.deinit(self.gpa);
        try self.scanRulingEvents(&ruled_ts, &body_ts, &wm, &exact);

        const ids = try self.store.allIds(self.gpa);
        defer self.gpa.free(ids);

        const Hit = struct { raiser: Ulid, decision: Ulid, ruled: i64, body: i64 };
        var hits: std.ArrayList(Hit) = .empty;
        defer hits.deinit(self.gpa);

        for (ids) |id| {
            if (!self.store.isDecision(id)) continue;
            const d = self.store.get(id) orelse continue;
            if (d.state != .done and d.state != .archived) continue;
            // A `done` transition with a real ts (the log's, or the snapshot's
            // `state_ts`), else (a snapshot that predates state ts) the
            // watermark it carries. Neither: skip rather than guess.
            const rts = ruled_ts.get(id) orelse wm.get(id) orelse continue;

            const raisers = try self.store.raisersOf(self.gpa, id);
            defer self.gpa.free(raisers);
            for (raisers) |tid| {
                const t = self.store.get(tid) orelse continue;
                if (t.state != .open and t.state != .blocked and t.state != .claimed) continue;
                // A compacted raiser's exact body time rides on its snapshot
                // `add`; only a snapshot older than that falls back to the
                // watermark (newest event folded), an upper bound on it.
                var bts = body_ts.get(tid) orelse 0;
                if (!exact.contains(tid)) bts = @max(bts, wm.get(tid) orelse 0);
                // STRICTLY after, not "at or after": a same-millisecond write
                // is not a meaningfully later one. Production timestamps are
                // wall-clock ms and typically hours-to-days apart, so this
                // only bites a fast synthetic fixture (see the selftest).
                if (bts <= rts) {
                    try hits.append(self.gpa, .{ .raiser = tid, .decision = id, .ruled = rts, .body = bts });
                }
            }
        }

        std.sort.pdq(Hit, hits.items, {}, struct {
            fn lt(_: void, a: Hit, b: Hit) bool {
                return std.mem.lessThan(u8, &a.raiser.text, &b.raiser.text);
            }
        }.lt);

        if (json) {
            try self.write("[");
            for (hits.items, 0..) |h, i| {
                if (i != 0) try self.write(",");
                var rb: [ulid.len]u8 = undefined;
                const rsid = try self.shortId(h.raiser, &rb);
                var db: [ulid.len]u8 = undefined;
                const dsid = try self.shortId(h.decision, &db);
                try self.print(
                    "{{\"raiser\":\"{s}\",\"raiser_short\":\"{s}\",\"decision\":\"{s}\",\"decision_short\":\"{s}\",\"ruled_ts\":{d},\"body_ts\":{d}}}",
                    .{ &h.raiser.text, rsid, &h.decision.text, dsid, h.ruled, h.body },
                );
            }
            try self.write("]\n");
        } else if (hits.items.len == 0) {
            try self.write("trk: stale-rulings: nothing — every open/blocked/claimed raiser has touched its body since its decision was ruled\n");
            return;
        } else {
            try self.print("trk: stale-rulings: {d} raiser task(s) not reconciled since their decision was ruled:\n", .{hits.items.len});
            for (hits.items) |h| {
                const t = self.store.get(h.raiser).?;
                var sb: [ulid.len]u8 = undefined;
                const sid = try self.shortId(h.raiser, &sb);
                var db: [ulid.len]u8 = undefined;
                const dsid = try self.shortId(h.decision, &db);
                try self.print("{s} {s}  {s}\n    raises ruled decision {s}\n", .{ self.markerFor(h.raiser, t.state), sid, t.title, dsid });
            }
        }

        if (hits.items.len != 0) return error.StaleRulings;
    }

    /// `trk lint [--json]` — see its help text. Stored inversions only; the
    /// ordering itself is already corrected at read time.
    fn cmdLint(self: *Cli, args: []const []const u8) Error!void {
        var json = false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, a, "-")) {
                return self.unknownFlag(a);
            } else {
                try self.write("trk: usage: trk lint [--json]\n");
                return error.UsageError;
            }
        }
        var eff = try self.store.effectiveRanks(self.gpa);
        defer eff.deinit(self.gpa);
        const inv = try self.store.inversions(self.gpa, &eff);
        defer self.gpa.free(inv);

        if (json) {
            try self.write("[");
            for (inv, 0..) |v, i| {
                if (i != 0) try self.write(",");
                var pb: [ulid.len]u8 = undefined;
                var wb: [ulid.len]u8 = undefined;
                const psid = try self.shortId(v.prereq, &pb);
                const wsid = try self.shortId(v.waiter, &wb);
                try self.print(
                    "{{\"prereq\":\"{s}\",\"prereq_short\":\"{s}\",\"prereq_rank\":{d},\"waiter\":\"{s}\",\"waiter_short\":\"{s}\",\"waiter_rank\":{d},\"other_waiters\":{d}}}",
                    .{
                        &v.prereq.text,
                        psid,
                        model.rankOf(self.store.get(v.prereq).?.priority),
                        &v.waiter.text,
                        wsid,
                        v.waiter_rank,
                        v.others,
                    },
                );
            }
            try self.write("]\n");
        } else if (inv.len == 0) {
            try self.write("trk: lint: clean — no prereq ranks below a task that waits on it\n");
            return;
        } else {
            try self.print("trk: lint: {d} prereq(s) rank below a task waiting on them:\n", .{inv.len});
            for (inv) |v| {
                var pb: [ulid.len]u8 = undefined;
                var wb: [ulid.len]u8 = undefined;
                const pt = self.store.get(v.prereq).?;
                const psid = try self.shortId(v.prereq, &pb);
                const wsid = try self.shortId(v.waiter, &wb);
                try self.print("prereq {s} (rank {d})  <- waited on by {s} (rank {d})", .{ psid, model.rankOf(pt.priority), wsid, v.waiter_rank });
                if (v.others != 0) try self.print(" and {d} more", .{v.others});
                try self.print("  {s}\n", .{pt.title});
            }
        }
        if (inv.len != 0) return error.PriorityInversions;
    }

    /// `trk provenance [<id>] [--known] [--json]` — see its help text; the walk
    /// is `Store.traceRuling`. A VERB rather than a `list` filter because the
    /// answer is not a per-task predicate: it is a walk over `cites`, and each
    /// failure needs a REASON and the point the chain broke, which a filtered
    /// row has nowhere to carry. Read-only, and `stale-rulings`' sibling: a
    /// reconciliation report that exits nonzero when it reports.
    fn cmdProvenance(self: *Cli, args: []const []const u8) Error!void {
        var json = false;
        var known = false;
        var id_arg: ?[]const u8 = null;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--known")) {
                known = true;
            } else if (a.len != 0 and a[0] == '-') {
                return self.unknownFlag(a);
            } else if (id_arg == null) {
                id_arg = a;
            } else {
                try self.write("trk: usage: trk provenance [<id>] [--known] [--json]\n");
                return error.UsageError;
            }
        }

        var ids: std.ArrayList(Ulid) = .empty;
        defer ids.deinit(self.gpa);
        if (id_arg) |a| {
            try ids.append(self.gpa, try self.resolve(a));
        } else {
            const all = try self.store.allIds(self.gpa);
            defer self.gpa.free(all);
            for (all) |tid| {
                const t = self.store.get(tid).?;
                if (self.store.isDecision(tid) and (t.state == .done or t.state == .archived))
                    try ids.append(self.gpa, tid);
            }
        }

        const Row = struct { id: Ulid, trace: tracker.store.Store.Trace };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(self.gpa);
        for (ids.items) |tid| {
            const tr = try self.store.traceRuling(tid);
            if (id_arg == null) {
                switch (tr) {
                    .traced => continue,
                    .failed => |f| if (known and f.reason == .unknown_by) continue,
                }
            }
            try rows.append(self.gpa, .{ .id = tid, .trace = tr });
        }

        var reported: usize = 0;
        for (rows.items) |r| {
            if (r.trace == .failed) reported += 1;
        }

        if (json) {
            try self.write("[");
            for (rows.items, 0..) |r, n| {
                if (n != 0) try self.write(",");
                const t = self.store.get(r.id).?;
                var sb: [ulid.len]u8 = undefined;
                try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"title\":", .{ &r.id.text, try self.shortId(r.id, &sb) });
                try self.writeJsonString(t.title);
                try self.write(",\"by\":");
                if (t.ruled_by) |by| try self.writeJsonString(by) else try self.write("null");
                switch (r.trace) {
                    .traced => try self.write(",\"traced\":true,\"reason\":null,\"at\":null,\"at_short\":null,\"cite\":null}"),
                    .failed => |f| {
                        var ab: [ulid.len]u8 = undefined;
                        try self.print(",\"traced\":false,\"reason\":\"{s}\",\"at\":\"{s}\",\"at_short\":\"{s}\",\"cite\":", .{
                            @tagName(f.reason), &f.at.text, try self.shortId(f.at, &ab),
                        });
                        if (f.cite) |c| try self.writeJsonString(c) else try self.write("null");
                        try self.write("}");
                    },
                }
            }
            try self.write("]\n");
        } else if (rows.items.len == 0) {
            try self.write("trk: provenance: nothing — every ruling traces back to a `scott` ruling or a doc citation\n");
        } else {
            for (rows.items) |r| {
                const t = self.store.get(r.id).?;
                var sb: [ulid.len]u8 = undefined;
                const sid = try self.shortId(r.id, &sb);
                switch (r.trace) {
                    .traced => try self.print("{s}  {s}\n    traced: every leaf is a scott ruling or a doc citation\n", .{ sid, t.title }),
                    .failed => |f| {
                        var ab: [ulid.len]u8 = undefined;
                        try self.print("{s}  {s}\n    {s}", .{ sid, t.title, provenanceReason(f.reason) });
                        if (!f.at.eql(r.id)) {
                            try self.print(" (at {s}", .{try self.shortId(f.at, &ab)});
                            if (self.store.get(f.at) == null) {
                                if (self.store.tombstoneFor(f.at)) |tb| {
                                    try self.print(", compacted \"{s}\"", .{tb.title});
                                    if (tb.ruled_by) |by| try self.print(", by {s}", .{by});
                                }
                            }
                            try self.write(")");
                        }
                        if (f.cite) |c| try self.print(" [cite {s}]", .{c});
                        try self.write("\n");
                    },
                }
            }
            if (reported != 0) try self.print("trk: provenance: {d} ruling(s) with no path back to Scott\n", .{reported});
        }
        if (reported != 0) return error.UntracedRulings;
    }

    fn provenanceReason(r: tracker.store.Store.TraceFail) []const u8 {
        return switch (r) {
            .unknown_by => "no `by` recorded (ruled before `rule --by`, or without it)",
            .unrecognized_by => "`by` is neither scott nor rec-bot",
            .no_cites => "rec-bot ruling that cites nothing",
            .cite_missing => "cites a task that is not in the store",
            .cite_unruled => "the task (or a cited task) is not a ruled decision",
            .cycle => "the cites loop back onto a ruling already on the path",
        };
    }

    /// `trk lost-appends [--json]` — see its help text; the scan is
    /// `Store.findLostAppends`.
    fn cmdLostAppends(self: *Cli, args: []const []const u8) Error!void {
        var json = false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (a.len > 0 and a[0] == '-') {
                return self.unknownFlag(a);
            } else {
                try self.write("trk: usage: trk lost-appends [--json]\n");
                return error.UsageError;
            }
        }
        const lost = try self.store.findLostAppends(self.gpa);
        defer {
            for (lost) |l| self.gpa.free(l.text);
            self.gpa.free(lost);
        }

        if (json) {
            try self.write("[");
            for (lost, 0..) |l, i| {
                if (i != 0) try self.write(",");
                var sb: [ulid.len]u8 = undefined;
                try self.print("{{\"id\":\"{s}\",\"short\":\"{s}\",\"lost_ts\":{d},\"clobber_ts\":{d},\"text\":", .{
                    &l.id.text, try self.shortId(l.id, &sb), l.lost_ts, l.clobber_ts,
                });
                try self.writeJsonString(l.text);
                try self.write("}");
            }
            try self.write("]\n");
        } else if (lost.len == 0) {
            try self.write("trk: lost-appends: nothing — no body write in the log discarded an earlier append\n");
            return;
        } else {
            try self.print("trk: lost-appends: {d} append(s) discarded by a later whole-body write:\n", .{lost.len});
            for (lost) |l| {
                var sb: [ulid.len]u8 = undefined;
                const sid = try self.shortId(l.id, &sb);
                const title = if (self.store.get(l.id)) |t| t.title else "";
                var b1: [32]u8 = undefined;
                var b2: [32]u8 = undefined;
                try self.print("{s}  {s}\n    {d} bytes written {s}, discarded {s}:\n", .{
                    sid, title, l.text.len, fmtTs(l.lost_ts, &b1), fmtTs(l.clobber_ts, &b2),
                });
                var it = std.mem.splitScalar(u8, l.text, '\n');
                while (it.next()) |line| try self.print("    | {s}\n", .{line});
            }
        }
        if (lost.len != 0) return error.LostAppends;
    }

    // ----------------------------------------------------------- tombstones

    /// `trk tombstones [--rebuild | --verify] [--json]` — read, back-fill, and
    /// verify the completeness of the index of ids `compact` physically GC'd
    /// (01M2M2K1J). See `store.tombstones_name`.
    fn cmdTombstones(self: *Cli, args: []const []const u8) Error!void {
        var rebuild = false;
        var json = false;
        var verify = false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "--rebuild")) {
                rebuild = true;
            } else if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--verify")) {
                verify = true;
            } else if (a.len > 0 and a[0] == '-') {
                return self.unknownFlag(a);
            } else {
                try self.write("trk: usage: trk tombstones [--rebuild | --verify] [--json]\n");
                return error.UsageError;
            }
        }
        if (verify) {
            if (rebuild or json) {
                try self.write("trk: usage: trk tombstones --verify takes no other flags\n");
                return error.UsageError;
            }
            return self.verifyTombstoneIndex();
        }
        if (rebuild) {
            try self.rebuildTombstones();
            // Same reason `compact` checks: `--rebuild` is the OTHER verb that
            // writes tombstones.jsonl, and can be the FIRST one to (a store
            // that has never run `compact` still has a rebuildable git
            // history). Without this, a repo whose only tombstones.jsonl write
            // ever came from `--rebuild` would carry an unpinned file with no
            // warning until some later `compact` happened to run.
            try self.warnUnpinnedAttrs();
        }

        if (json) {
            try self.write("[");
            for (self.store.tombstones.items, 0..) |*tb, i| {
                if (i != 0) try self.write(",");
                try self.showTombstoneJson(tb);
            }
            try self.write("]\n");
            return;
        }
        if (self.store.tombstones.items.len == 0) {
            // The hint is suppressed right after a rebuild: telling someone to
            // run the command they just ran reads as a failure, when in fact it
            // is the clean answer — nothing in this store was ever compacted
            // away. (Observed on trk's own tracker, 2026-09-16.)
            if (rebuild) {
                try self.write("trk: tombstones: none — nothing in this store's history was ever compacted away.\n");
            } else {
                try self.print(
                    "trk: tombstones: none recorded in .tracker/{s}. If this repo has ever run " ++
                        "`trk compact`, its already-compacted ids are recoverable — run " ++
                        "`trk tombstones --rebuild`.\n",
                    .{tracker.store.tombstones_name},
                );
            }
            return;
        }
        try self.print("trk: {d} compacted task(s) on record:\n", .{self.store.tombstones.items.len});
        for (self.store.tombstones.items) |*tb| {
            var buf: [32]u8 = undefined;
            try self.print("  {s}  {s:<9}  {s}\n      {s}  ({s})\n", .{
                tb.short orelse &tb.id.text,
                tb.reason.token(),
                tb.title,
                &tb.id.text,
                if (tb.ts != 0) fmtTs(tb.ts, &buf) else tb.src.token(),
            });
        }
    }

    /// id -> the best record recovered so far from a log-history replay.
    /// `title`/`reason` each carry the ts of the event they came from, so a
    /// later `setTitle`/`setState` wins regardless of the order the history
    /// walk hands them over. An id can (and for a "ghost" — see
    /// `scanLogHistoryForIds` — routinely does) end up with an entry whose
    /// `title`/`reason` never move off their zero-value defaults: it was
    /// referenced (an edge, a `setBody`, a `tag`, ...) but never NAMED by any
    /// committed event.
    const RebuildRec = struct {
        short: ?[]const u8 = null,
        title: []const u8 = "",
        title_ts: i64 = -1,
        reason: tracker.store.Tombstone.Reason = .unknown,
        reason_ts: i64 = -1,
        /// The arcs this id was a direct member of, reconstructed from the
        /// `in`/`unin` events in the same history (01M2V2TYC). Allocated out of
        /// the caller's `ra` arena, like `title`/`short`.
        arcs: std.ArrayListUnmanaged(Ulid) = .empty,
        /// The decisions this id raised, reconstructed from the `raises`/
        /// `unraises` events in the same history by the identical
        /// surviving-pair rule (01M2VFW5F).
        raised: std.ArrayListUnmanaged(Ulid) = .empty,
        /// Newest `decisionDeclare` / `setRuling` seen (ts last-wins), for the
        /// compacted decision's record (01M8NRG4R).
        decision: bool = false,
        decision_ts: i64 = -1,
        ruled_by: ?[]const u8 = null,
        ruled_ts: i64 = -1,
        cites: []const []const u8 = &.{},
        /// Every `setBody`/`appendBody` seen for this id, in history order
        /// (NOT fold order); `Store.foldBodyEvents` orders and folds them.
        body_events: std.ArrayListUnmanaged(tracker.store.BodyEvent) = .empty,
    };

    /// Replay `.tracker/log.jsonl`'s FULL git history (`git log --all -p`) —
    /// the only surviving record of an id compacted before the tombstone index
    /// existed — and return one `RebuildRec` per distinct id ANY event in that
    /// history OWNS. Shared by `rebuildTombstones` (which entombs the result)
    /// and `verifyTombstoneIndex` (which only checks it against what is
    /// already live/entombed): one scan, one notion of "every id history ever
    /// carried", so the two can never drift into disagreeing about what that
    /// set is.
    ///
    /// WHY GIT AND NOT THE STORE: there is nothing else left. `compact` excludes
    /// the task from the snapshot and truncates the log, so no file under
    /// `.tracker/` mentions the id afterwards. `.tracker/backup/` holds only the
    /// last `compact.backup_retain` runs and is gitignored. Git history is where
    /// `scripts/dangling-tracker-id-lint.sh` recovers it, and this is that same
    /// scan — run ONCE and persisted, rather than once per question.
    ///
    /// `--all`, unlike `cmdStale`'s deliberately-ancestry-only scan: this asks
    /// "did this id EVER exist", and an id minted on a branch nobody merged
    /// still existed. A false LIVE would be dangerous; a false EXISTED is not —
    /// the record says plainly that it is gone.
    ///
    /// MEMBERSHIP is decided by `model.eventTaskIds` — the same "who does this
    /// event name" rule `compact`'s ghost detector (`!t.has_add`) relies on:
    /// one id for a scalar op, two for an edge (`dep`/`undep`/`in`/`unin`),
    /// none for `setDocPath` (it names a doc, not a task). TITLE/REASON
    /// recovery is a narrower, separate switch over just `add`/`setTitle`/
    /// `setShort`/`setState` (the only kinds that carry one) — but every id an
    /// EARLIER version of this function would have silently dropped when its
    /// history held only non-naming events is still returned here, with those
    /// fields at their defaults. That gap was not hypothetical:
    /// `01KVR2E1KTXC65HD5175N373AH`'s full committed history (verified by a
    /// direct `git log --all -p` read, 01M2N8WMD) is exactly `setBody` + `dep`
    /// — no `add`/`setTitle`/`setShort`/`setState` event anywhere — which is
    /// precisely `compact`'s "ghost" class: an id the fold only ever saw
    /// REFERENCED, never `add`ed. A compaction that predates the tombstone
    /// index (01M2M2K1J) is the one place a ghost's entombment depends on THIS
    /// scan recovering it, so membership must not be keyed on the title-
    /// bearing ops alone.
    ///
    /// Strings are allocated out of `ra` (caller-owned; must outlive the
    /// returned map). The map's own storage is `self.gpa` — the caller frees
    /// it with `.deinit(self.gpa)`.
    fn scanLogHistoryForIds(self: *Cli, ra: std.mem.Allocator) Error!std.AutoHashMapUnmanaged([ulid.len]u8, RebuildRec) {
        const log_path = tracker.store.tracker_subdir ++ "/" ++ tracker.store.log_name;
        const result = std.process.run(self.gpa, self.io, .{
            .argv = &.{ "git", "log", "--all", "-p", "--no-color", "--", log_path },
            .cwd = .{ .dir = self.dir },
        }) catch |e| {
            try self.print(
                "trk: tombstones: failed to run 'git log': {s} (is the store root a git repo, and is git on PATH?)\n",
                .{@errorName(e)},
            );
            return error.GitLogFailed;
        };
        defer self.gpa.free(result.stdout);
        defer self.gpa.free(result.stderr);
        const exited_ok = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_ok) {
            try self.print("trk: tombstones: 'git log' failed: {s}\n", .{std.mem.trimEnd(u8, result.stderr, " \t\r\n")});
            return error.GitLogFailed;
        }

        var recs = std.AutoHashMapUnmanaged([ulid.len]u8, RebuildRec){};
        errdefer recs.deinit(self.gpa);

        // Membership reconstruction (01M2V2TYC). `compact` records a task's
        // arcs at the moment it collects it, when the edges are still in the
        // store — which is why the feature works going FORWARD, and why every
        // record this scan back-filled before now carried `"arcs":[]` by
        // construction (measured: 2521 of 2521 on the Enix store). The `in`
        // edges are right here in the same history the scan already reads end
        // to end; they just were not being read.
        //
        // The rule mirrors the FOLD exactly (`Store.apply`'s `.unin`), and is
        // NOT the largest-ts last-write-wins used for title/state above: `unin`
        // records a permanent tombstone for the (task, arc) pair, so a later
        // `in` for the same pair is blocked regardless of append order. So a
        // member iff some `in` for the pair exists and no `unin` for it does,
        // anywhere in history. Two flat pair sets say that without needing the
        // history in order — just as well, since `git log --all -p` is not in
        // any order the fold would recognize.
        //
        // Direct `in` edges only, matching what `compact` writes — not
        // reachability-derived membership, which `dep` can create as a side
        // effect. A tombstone answers "what was this", and `in` is the part
        // that was DECLARED about it.
        const Pair = [2 * ulid.len]u8;
        var in_pairs = std.AutoHashMapUnmanaged(Pair, void){};
        defer in_pairs.deinit(self.gpa);
        var unin_pairs = std.AutoHashMapUnmanaged(Pair, void){};
        defer unin_pairs.deinit(self.gpa);
        // `raises`/`unraises` follow the IDENTICAL rule, for the identical
        // reason: `unraises` is a permanent fold tombstone for the pair, so a
        // later `raises` is blocked regardless of append order (01M2VFW5F).
        var raises_pairs = std.AutoHashMapUnmanaged(Pair, void){};
        defer raises_pairs.deinit(self.gpa);
        var unraises_pairs = std.AutoHashMapUnmanaged(Pair, void){};
        defer unraises_pairs.deinit(self.gpa);

        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        // `git log` lists newest first; (commit_no, line_no) recovers file
        // order for the body fold's equal-ts tie-break (`BodyEvent.ord`).
        var commit_no: u64 = 0;
        var line_no: u64 = 0;
        while (lines.next()) |raw| {
            if (std.mem.startsWith(u8, raw, "commit ")) {
                commit_no += 1;
                line_no = 0;
            }
            line_no += 1;
            // Only ADDED diff lines are log content; `-` lines are the same
            // content leaving (a compact's truncation) and `+++`/`---` are
            // headers. A log line is a JSON object, so require the brace.
            if (raw.len < 2 or raw[0] != '+' or raw[1] != '{') continue;
            const line = std.mem.trimEnd(u8, raw[1..], " \t\r");
            const ev = codec.decode(self.gpa, line) catch |e| {
                if (e == error.OutOfMemory) return e;
                continue;
            };
            defer codec.freeEvent(self.gpa, ev);

            // Every id this event OWNS gets an entry, independent of whether
            // it also carries a title/state (see the doc comment above).
            for (model.eventTaskIds(ev)) |maybe_id| {
                const id = maybe_id orelse continue;
                const gop = try recs.getOrPut(self.gpa, id.text);
                if (!gop.found_existing) gop.value_ptr.* = .{};
            }

            switch (ev) {
                .add => |a| {
                    const gop = try recs.getOrPut(self.gpa, a.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    if (a.short) |s| gop.value_ptr.short = try ra.dupe(u8, s);
                    if (a.ts > gop.value_ptr.title_ts) {
                        gop.value_ptr.title = try ra.dupe(u8, a.title);
                        gop.value_ptr.title_ts = a.ts;
                    }
                },
                .setTitle => |s| {
                    const gop = try recs.getOrPut(self.gpa, s.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    if (s.ts > gop.value_ptr.title_ts) {
                        gop.value_ptr.title = try ra.dupe(u8, s.title);
                        gop.value_ptr.title_ts = s.ts;
                    }
                },
                .setShort => |s| {
                    const gop = try recs.getOrPut(self.gpa, s.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    gop.value_ptr.short = try ra.dupe(u8, s.short);
                },
                .setState => |s| {
                    const gop = try recs.getOrPut(self.gpa, s.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    if (s.ts > gop.value_ptr.reason_ts) {
                        gop.value_ptr.reason = .{ .state = s.state };
                        gop.value_ptr.reason_ts = s.ts;
                    }
                },
                inline .setBody, .appendBody => |b, tag| {
                    const gop = try recs.getOrPut(self.gpa, b.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    const text = if (tag == .setBody) b.body else b.text;
                    try gop.value_ptr.body_events.append(ra, .{
                        .ts = b.ts,
                        .append = tag == .appendBody,
                        .text = try ra.dupe(u8, text),
                        .ord = ((std.math.maxInt(u32) - commit_no) << 32) | line_no,
                    });
                },
                .decisionDeclare => |x| {
                    const gop = try recs.getOrPut(self.gpa, x.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    if (x.ts > gop.value_ptr.decision_ts) {
                        gop.value_ptr.decision = x.declared;
                        gop.value_ptr.decision_ts = x.ts;
                    }
                },
                .setRuling => |x| {
                    const gop = try recs.getOrPut(self.gpa, x.id.text);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    if (x.ts > gop.value_ptr.ruled_ts) {
                        gop.value_ptr.ruled_by = try ra.dupe(u8, x.by);
                        const cs = try ra.alloc([]const u8, x.cites.len);
                        for (x.cites, 0..) |c, i| cs[i] = try ra.dupe(u8, c);
                        gop.value_ptr.cites = cs;
                        gop.value_ptr.ruled_ts = x.ts;
                    }
                },
                .in => |x| try in_pairs.put(self.gpa, pairKey(x.task, x.arc), {}),
                .unin => |x| try unin_pairs.put(self.gpa, pairKey(x.task, x.arc), {}),
                .raises => |x| try raises_pairs.put(self.gpa, pairKey(x.task, x.decision), {}),
                .unraises => |x| try unraises_pairs.put(self.gpa, pairKey(x.task, x.decision), {}),
                else => {},
            }
        }

        // Every surviving `in` becomes an arc on its task's record.
        var pit = in_pairs.keyIterator();
        while (pit.next()) |pk| {
            if (unin_pairs.contains(pk.*)) continue;
            const task: [ulid.len]u8 = pk[0..ulid.len].*;
            const arc: [ulid.len]u8 = pk[ulid.len..][0..ulid.len].*;
            const gop = try recs.getOrPut(self.gpa, task);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            try gop.value_ptr.arcs.append(ra, .{ .text = arc });
        }
        // Every surviving `raises` becomes a `raised` entry on its RAISER's
        // record — the task side, matching where the tombstone keeps it.
        var qit = raises_pairs.keyIterator();
        while (qit.next()) |pk| {
            if (unraises_pairs.contains(pk.*)) continue;
            const task: [ulid.len]u8 = pk[0..ulid.len].*;
            const decision: [ulid.len]u8 = pk[ulid.len..][0..ulid.len].*;
            const gop = try recs.getOrPut(self.gpa, task);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            try gop.value_ptr.raised.append(ra, .{ .text = decision });
        }

        // Sorted, because hash-map iteration order would otherwise make the
        // rebuilt file differ run to run for no reason — and it is committed.
        var rit = recs.valueIterator();
        while (rit.next()) |rec| {
            std.sort.pdq(Ulid, rec.arcs.items, {}, Ulid.lessThan);
            std.sort.pdq(Ulid, rec.raised.items, {}, Ulid.lessThan);
        }

        return recs;
    }

    /// The (task, arc) key the membership sets above are built on: the two
    /// 26-char ULID texts concatenated, so an edge is one hashable value.
    fn pairKey(task: Ulid, arc: Ulid) [2 * ulid.len]u8 {
        var k: [2 * ulid.len]u8 = undefined;
        @memcpy(k[0..ulid.len], &task.text);
        @memcpy(k[ulid.len..], &arc.text);
        return k;
    }

    /// Back-fill the tombstone index from `.tracker/log.jsonl`'s FULL git
    /// history via `scanLogHistoryForIds`, entombing every recovered id that
    /// is neither live nor already recorded.
    fn rebuildTombstones(self: *Cli) Error!void {
        const log_path = tracker.store.tracker_subdir ++ "/" ++ tracker.store.log_name;
        // Every recovered title/short is copied out of a decoded event that is
        // freed on the next loop iteration, and there are thousands of them.
        // One arena freed at the end beats tracking each string: the records
        // are write-once and all die together, and the rows handed to
        // `appendTombstones` below borrow from it while it is still alive.
        var rec_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer rec_arena.deinit();
        var recs = try self.scanLogHistoryForIds(rec_arena.allocator());
        defer recs.deinit(self.gpa);

        // Entomb every recovered id that is neither live nor already recorded.
        // `appendTombstones` re-checks the index itself; the live check is here
        // because writing a tombstone for a LIVE id is the one error this
        // mechanism must never make — `show` would then call a live task gone.
        var rows: std.ArrayList(tracker.store.Tombstone) = .empty;
        defer rows.deinit(self.gpa);
        var it = recs.iterator();
        while (it.next()) |e| {
            const id = Ulid{ .text = e.key_ptr.* };
            if (self.store.get(id) != null) continue;
            try rows.append(self.gpa, .{
                .id = id,
                .short = e.value_ptr.short,
                .title = e.value_ptr.title,
                .reason = e.value_ptr.reason,
                .arcs = e.value_ptr.arcs.items,
                .raised = e.value_ptr.raised.items,
                .decision = tracker.store.Tombstone.Decision.of(e.value_ptr.decision),
                .ruled_by = e.value_ptr.ruled_by,
                .cites = e.value_ptr.cites,
                .ts = 0,
                .src = .@"git-history",
            });
        }
        std.sort.pdq(tracker.store.Tombstone, rows.items, {}, tombstoneIdLessThan);

        var sub = self.dir.createDirPathOpen(self.io, tracker.store.tracker_subdir, .{}) catch |e| {
            try self.print("trk: tombstones: cannot open .tracker/: {s}\n", .{@errorName(e)});
            return e;
        };
        defer sub.close(self.io);
        const written = try self.store.appendTombstones(sub, rows.items);

        // Backfill final bodies (01M3YMBZP) for every id that is tombstoned
        // now (just entombed or already on record) and has no body line yet.
        // Idempotent: a second run finds the line and skips the id.
        var have = try self.store.tombstoneBodyIds(self.gpa);
        defer have.deinit(self.gpa);
        var body_rows: std.ArrayList(Store.BodyRow) = .empty;
        defer body_rows.deinit(self.gpa);
        var bit = recs.iterator();
        while (bit.next()) |e| {
            const id = Ulid{ .text = e.key_ptr.* };
            if (self.store.get(id) != null) continue;
            if (have.contains(id.text)) continue;
            if (e.value_ptr.body_events.items.len == 0) continue;
            if (self.store.lookupTombstone(&id.text) == .none and !rowsContain(rows.items, id)) continue;
            const body = try tracker.store.foldBodyEvents(rec_arena.allocator(), e.value_ptr.body_events.items);
            try body_rows.append(self.gpa, .{ .id = id, .body = body });
        }
        std.sort.pdq(Store.BodyRow, body_rows.items, {}, struct {
            fn lt(_: void, a: Store.BodyRow, b: Store.BodyRow) bool {
                return std.mem.lessThan(u8, &a.id.text, &b.id.text);
            }
        }.lt);
        const bodies_written = try self.store.appendTombstoneBodies(sub, body_rows.items);
        // Re-fold so the listing below (and any later lookup in this process)
        // sees what was just written — the in-memory index was built at load.
        try self.store.loadTombstones();
        try self.print(
            "trk: tombstones: scanned {d} distinct id(s) in the full history of {s}; " ++
                "{d} new tombstone(s) recorded, {d} existing record(s) upgraded, " ++
                "{d} already complete or still live; {d} body line(s) backfilled.\n",
            .{ recs.count(), log_path, written.new, written.upgraded, recs.count() - written.total(), bodies_written },
        );
    }

    /// `trk tombstones --verify`: the STANDING CHECK 01M2N8WMD asked for —
    /// assert, rather than trust, that the tombstone index is COMPLETE.
    ///
    /// Computes the same structural id set `scanLogHistoryForIds` computes for
    /// `--rebuild`, then asserts (structural set) - (live) - (tombstoned) is
    /// EMPTY. Before this existed, the only thing anyone could check was the
    /// back-fill's OWN reported count ("N new tombstone(s) recorded") — which
    /// reads as coverage but proves nothing: a `--rebuild` that silently
    /// missed a class of ids (exactly what this file's `--rebuild` fix just
    /// closed) would report a clean run and never be caught by anything
    /// short of the by-hand cross-check 01M2N8WMD did manually. This is that
    /// cross-check, made a real command so a regression in `eventTaskIds`
    /// coverage — or a future op variant nobody remembered to wire in — FAILS
    /// LOUD instead of degrading back into the silent gap (rule 5,
    /// docs/debugging.md: a check must be able to fail, and something must
    /// assert on it).
    ///
    /// Read-only: unlike `--rebuild`, never writes `tombstones.jsonl` — a
    /// verify that could also silently repair would stop being a check that
    /// FAILS and just become `--rebuild` under another name.
    ///
    /// Cost: one `git log --all -p` walk, same as `--rebuild` (~31s on a
    /// 10,574-commit repo per that command's own measurement; ~80s measured on
    /// Enix's larger tracker history, 01M2N8WMD) — mechanical but NOT cheap
    /// enough to run on every `trk` invocation or every commit. See
    /// `docs/design.md` "Tombstone index completeness" for why this lives here
    /// (a `trk` subcommand) rather than as an Enix-side lint reimplementing the
    /// same walk, and why it stays an opt-in command rather than a `next`/
    /// `list`-style default.
    fn verifyTombstoneIndex(self: *Cli) Error!void {
        const log_path = tracker.store.tracker_subdir ++ "/" ++ tracker.store.log_name;
        var rec_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer rec_arena.deinit();
        var recs = try self.scanLogHistoryForIds(rec_arena.allocator());
        defer recs.deinit(self.gpa);

        var missing: std.ArrayList(tracker.store.Tombstone) = .empty;
        defer missing.deinit(self.gpa);
        var it = recs.iterator();
        while (it.next()) |e| {
            const id = Ulid{ .text = e.key_ptr.* };
            if (self.store.get(id) != null) continue; // live — not a gap
            if (self.store.lookupTombstone(&id.text) != .none) continue; // already entombed
            try missing.append(self.gpa, .{
                .id = id,
                .short = e.value_ptr.short,
                .title = e.value_ptr.title,
                .reason = e.value_ptr.reason,
                .arcs = &.{},
                .ts = 0,
                .src = .@"git-history",
            });
        }

        if (missing.items.len == 0) {
            try self.print(
                "trk: tombstones: verify OK — {d} distinct id(s) in the full history of {s}, " ++
                    "every one live or entombed.\n",
                .{ recs.count(), log_path },
            );
            return;
        }

        std.sort.pdq(tracker.store.Tombstone, missing.items, {}, tombstoneIdLessThan);
        try self.print(
            "trk: tombstones: verify FAILED — {d} of {d} distinct id(s) in the full history of {s} are " ++
                "neither live nor entombed (provably existed, provably gone, recorded nowhere):\n",
            .{ missing.items.len, recs.count(), log_path },
        );
        for (missing.items) |tb| {
            try self.print("  {s}  {s:<9}  {s}\n", .{
                &tb.id.text,
                tb.reason.token(),
                if (tb.title.len != 0) tb.title else "(not recorded)",
            });
        }
        try self.print(
            "trk: tombstones: run `trk tombstones --rebuild` to entomb them, or investigate why " ++
                "--rebuild itself isn't (a regression in --rebuild's own id-membership coverage is " ++
                "exactly what this check exists to catch).\n",
            .{},
        );
        return error.TombstoneIndexIncomplete;
    }

    fn rowsContain(rows: []const tracker.store.Tombstone, id: Ulid) bool {
        for (rows) |r| if (r.id.eql(id)) return true;
        return false;
    }

    fn tombstoneIdLessThan(_: void, lhs: tracker.store.Tombstone, rhs: tracker.store.Tombstone) bool {
        return std.mem.lessThan(u8, &lhs.id.text, &rhs.id.text);
    }
};

// ----------------------------------------------------------- timestamp formatter

/// Split a `--doc` value `doc_id` or `doc_id#section` into its parts.
fn splitDocRef(s: []const u8) struct { doc_id: []const u8, section_id: ?[]const u8 } {
    if (std.mem.findScalar(u8, s, '#')) |h| {
        return .{ .doc_id = s[0..h], .section_id = s[h + 1 ..] };
    }
    return .{ .doc_id = s, .section_id = null };
}

/// The part of a `--flag=value` argument before the `=` (the whole arg when none).
fn flagName(arg: []const u8) []const u8 {
    return if (std.mem.findScalar(u8, arg, '=')) |e| arg[0..e] else arg;
}

/// A git sha as `archive --landed` takes it: 7-40 hex characters.
pub fn looksLikeSha(s: []const u8) bool {
    if (s.len < 7 or s.len > 40) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// A fixed-width field of ASCII digits only (no sign, no `_`, which
/// `std.fmt.parseInt` would accept).
fn digitsField(f: []const u8) ?i64 {
    for (f) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, f, 10) catch null;
}

/// A time argument: epoch milliseconds (all digits, 11+ of them, so a bare year
/// never parses as one) or UTC `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM:SS`,
/// `YYYY-MM-DD HH:MM:SS`, each optionally ending in `Z`. The calendar is
/// checked (days per month, leap years); seconds are 0-59. null on anything else.
pub fn parseTimeArg(s: []const u8) ?i64 {
    var all_digits = s.len > 0;
    for (s) |c| if (!std.ascii.isDigit(c)) {
        all_digits = false;
    };
    if (all_digits) {
        if (s.len < 11) return null;
        return std.fmt.parseInt(i64, s, 10) catch null;
    }
    var t = s;
    if (t.len > 0 and t[t.len - 1] == 'Z') t = t[0 .. t.len - 1];
    if (t.len != 10 and t.len != 19) return null;
    const y = digitsField(t[0..4]) orelse return null;
    const mo = digitsField(t[5..7]) orelse return null;
    const d = digitsField(t[8..10]) orelse return null;
    if (t[4] != '-' or t[7] != '-') return null;
    if (mo < 1 or mo > 12 or d < 1) return null;
    const leap = (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
    const mdays = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (d > mdays[@intCast(mo - 1)]) return null;
    var h: i64 = 0;
    var mi: i64 = 0;
    var sec: i64 = 0;
    if (t.len == 19) {
        if ((t[10] != 'T' and t[10] != ' ') or t[13] != ':' or t[16] != ':') return null;
        h = digitsField(t[11..13]) orelse return null;
        mi = digitsField(t[14..16]) orelse return null;
        sec = digitsField(t[17..19]) orelse return null;
        if (h > 23 or mi > 59 or sec > 59) return null;
    }
    // days-from-civil (Hinnant), the inverse of fmtTs.
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(mo + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return (days * 86400 + h * 3600 + mi * 60 + sec) * 1000;
}

/// Format a Unix-epoch millisecond timestamp as "YYYY-MM-DD HH:MM:SS" (UTC).
/// ts=0 (unknown/legacy) renders as "????-??-?? ??:??:??".
/// `buf` must be at least 32 bytes; returns a slice into it.
fn fmtTs(ms: i64, buf: []u8) []const u8 {
    std.debug.assert(buf.len >= 32);
    // Year 0..9999 only: a wire ts outside that has no 4-digit civil date (and
    // a negative year cannot be formatted unsigned).
    const in_range = ms >= -62167219200000 and ms <= 253402300799999;
    if (ms == 0 or !in_range) {
        const s = "????-??-?? ??:??:??";
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    const secs = @divFloor(ms, 1000);
    const secs_in_day: u32 = @intCast(@mod(secs, 86400));
    const hour: u32 = secs_in_day / 3600;
    const min: u32 = (secs_in_day % 3600) / 60;
    const sec: u32 = secs_in_day % 60;

    // Civil-from-days algorithm (Hinnant): days since epoch -> year/month/day.
    const z: i64 = @divFloor(secs, 86400) + 719468;
    const era: i64 = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: u32 = @intCast(z - era * 146097);
    const yoe: u32 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u32 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u32 = (5 * doy + 2) / 153;
    const d: u32 = doy - (153 * mp + 2) / 5 + 1;
    const m: u32 = if (mp < 10) mp + 3 else mp - 9;
    const yr: i64 = y + if (m <= 2) @as(i64, 1) else 0;

    // Write into a fixed-size sub-buffer (19 chars for "YYYY-MM-DD HH:MM:SS").
    // Year is formatted unsigned: zero-padding a signed int prints an explicit
    // "+" sign (std.fmt since 0.15), which corrupted date slices like [0..10].
    var tmp: [32]u8 = undefined;
    const out = std.mem.print(&tmp, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(yr)), m, d, hour, min, sec,
    }) catch "0000-00-00 00:00:00";
    @memcpy(buf[0..out.len], out);
    return buf[0..out.len];
}

// ----------------------------------------------------------- free helpers

fn containsId(haystack: []const Ulid, needle: Ulid) bool {
    for (haystack) |h| if (h.eql(needle)) return true;
    return false;
}

/// Equality over two optional strings: both null, or both non-null and
/// byte-equal. Used by `cmdArchive`'s destination grouping — two tasks share
/// a changelog group iff their resolved destinations compare equal here.
fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// DEPRECATED: the cosmetic pre-`arcDeclare` arc marker. Not a definition of
/// arc-ness (that's `Store.isArc`, which already reads this same `arc:` prefix
/// as a backward-compat fallback) — this standalone helper survives only as
/// `trk migrate-arcs`'s "does this task need converting" check.
fn hasArcTag(t: Task) bool {
    for (t.tags.items) |tg| {
        if (std.mem.startsWith(u8, tg, "arc:")) return true;
    }
    return false;
}

fn hasTag(t: Task, tag: []const u8) bool {
    for (t.tags.items) |tg| if (std.mem.eql(u8, tg, tag)) return true;
    return false;
}

/// True iff `t` carries ANY tag in `tags` — the `--not-tag` exclusion test
/// (repeatable, ANDed as an exclusion: absence of every listed tag is
/// required to pass). An empty `tags` list matches nothing (no `--not-tag`
/// given), so the filter is a no-op by default.
fn hasAnyTag(t: Task, tags: []const []const u8) bool {
    for (tags) |tag| if (hasTag(t, tag)) return true;
    return false;
}

/// Where and how search terms match (01M6RFY2C). `title`/`body`/`tags` scope
/// WHERE a term is looked for (`--in`; default all three) and apply equally to
/// `--not-word`: one notion of "the text a term is checked against", so
/// `--in title X --not-word Y` drops only tasks whose TITLE has Y. `any` makes
/// positive terms OR instead of AND (`--any`; `--not-word` is always OR).
/// `snippet` is `--snippet N`, the excerpt radius in bytes.
const Search = struct {
    title: bool = true,
    body: bool = true,
    tags: bool = true,
    any: bool = false,
    snippet: ?usize = null,
};

/// True iff `word` appears (case-insensitively) in the in-scope fields of the
/// task: title, body, or any tag. Tags are included by default so `--word
/// parser` catches `#arc:parser-rewrite`.
fn wordMatches(t: Task, word: []const u8, sc: Search) bool {
    if (sc.title and containsSubCI(t.title, word)) return true;
    if (sc.body and containsSubCI(t.body, word)) return true;
    if (sc.tags) for (t.tags.items) |tg| if (containsSubCI(tg, word)) return true;
    return false;
}

/// Positive terms: AND across them (default) or OR under `--any`, each via
/// `wordMatches`. An empty term list matches everything (no `--word`/positional
/// filter given), `--any` or not.
fn allWordsMatch(t: Task, words: []const []const u8, sc: Search) bool {
    if (words.len == 0) return true;
    if (sc.any) return anyWordMatches(t, words, sc);
    for (words) |w| if (!wordMatches(t, w, sc)) return false;
    return true;
}

/// `--not-word`'s test (and `--any`'s): does ANY term match (same in-scope
/// rule as `wordMatches`)?
fn anyWordMatches(t: Task, words: []const []const u8, sc: Search) bool {
    for (words) |w| if (wordMatches(t, w, sc)) return true;
    return false;
}

/// A compacted row's version of `wordMatches`: it keeps a title and (in
/// `tombstone-bodies.jsonl`) a final body, never tags, so `tags` scope can
/// never match it. `body` is null when none was read or none is recorded.
fn tombWordMatches(title: []const u8, body: ?[]const u8, word: []const u8, sc: Search) bool {
    if (sc.title and containsSubCI(title, word)) return true;
    if (sc.body) if (body) |b| if (containsSubCI(b, word)) return true;
    return false;
}

fn tombAllWordsMatch(title: []const u8, body: ?[]const u8, words: []const []const u8, sc: Search) bool {
    if (words.len == 0) return true;
    if (sc.any) return tombAnyWordMatches(title, body, words, sc);
    for (words) |w| if (!tombWordMatches(title, body, w, sc)) return false;
    return true;
}

fn tombAnyWordMatches(title: []const u8, body: ?[]const u8, words: []const []const u8, sc: Search) bool {
    for (words) |w| if (tombWordMatches(title, body, w, sc)) return true;
    return false;
}

/// One `--snippet` excerpt: the field it came from and the text. `text` is
/// owned (free with `freeSnips`).
const Snip = struct { field: []const u8, text: []u8 };

fn freeSnips(gpa: std.mem.Allocator, snips: []Snip) void {
    for (snips) |sn| gpa.free(sn.text);
    gpa.free(snips);
}

/// `s` with every whitespace run collapsed to one space (an excerpt is one line).
fn collapseWs(gpa: std.mem.Allocator, str: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_ws = false;
    for (str) |c| {
        if (c == ' ' or c == '\n' or c == '\r' or c == '\t') {
            if (!in_ws) try out.append(gpa, ' ');
            in_ws = true;
        } else {
            in_ws = false;
            try out.append(gpa, c);
        }
    }
    return try out.toOwnedSlice(gpa);
}

fn isUtf8Cont(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

/// An excerpt of `hay` of up to `n` CHARACTERS (Unicode codepoints) either side
/// of the earliest match of any of `words`, or null if none matches. Whitespace
/// is collapsed FIRST (to one space per run, in the terms too), then the window
/// is cut, so the window is n real characters and one line. The cut walks
/// whole codepoints, so it can never land inside one; a cut edge is marked with
/// an ellipsis. Caller-owned.
fn excerptOf(gpa: std.mem.Allocator, hay_raw: []const u8, words: []const []const u8, n: usize) !?[]u8 {
    const hay = try collapseWs(gpa, hay_raw);
    defer gpa.free(hay);
    var best: ?usize = null;
    var best_len: usize = 0;
    for (words) |w| {
        const cw = try collapseWs(gpa, w);
        defer gpa.free(cw);
        if (cw.len == 0) continue;
        if (std.ascii.findIgnoreCase(hay, cw)) |ix| {
            if (best == null or ix < best.?) {
                best = ix;
                best_len = cw.len;
            }
        }
    }
    const ix = best orelse return null;
    var start = ix;
    var k: usize = 0;
    while (start > 0 and k < n) : (k += 1) {
        start -= 1;
        while (start > 0 and isUtf8Cont(hay[start])) start -= 1;
    }
    var end = ix + best_len;
    k = 0;
    while (end < hay.len and k < n) : (k += 1) {
        end += 1;
        while (end < hay.len and isUtf8Cont(hay[end])) end += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (start > 0) try out.appendSlice(gpa, "\u{2026}");
    try out.appendSlice(gpa, hay[start..end]);
    if (end < hay.len) try out.appendSlice(gpa, "\u{2026}");
    return try out.toOwnedSlice(gpa);
}

/// `--snippet`'s per-row excerpts: at most one per field (title, body, first
/// matching tag), only for fields in scope that match. `body` is null when the
/// row has none to offer.
fn buildSnips(gpa: std.mem.Allocator, title: []const u8, body: ?[]const u8, tags: []const []const u8, words: []const []const u8, sc: Search) ![]Snip {
    const n = sc.snippet orelse return try gpa.alloc(Snip, 0);
    var list: std.ArrayList(Snip) = .empty;
    errdefer {
        for (list.items) |sn| gpa.free(sn.text);
        list.deinit(gpa);
    }
    if (sc.title) if (try excerptOf(gpa, title, words, n)) |x| {
        errdefer gpa.free(x);
        try list.append(gpa, .{ .field = "title", .text = x });
    };
    if (sc.body) if (body) |b| if (try excerptOf(gpa, b, words, n)) |x| {
        errdefer gpa.free(x);
        try list.append(gpa, .{ .field = "body", .text = x });
    };
    if (sc.tags) for (tags) |tg| if (try excerptOf(gpa, tg, words, n)) |x| {
        errdefer gpa.free(x);
        try list.append(gpa, .{ .field = "tags", .text = x });
        break;
    };
    return try list.toOwnedSlice(gpa);
}

fn containsSubCI(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

/// Is this task still not-yet-built work (shown in the TODO projection)?
/// open + blocked + claimed + submitted are pending (a lease is work in hand;
/// a submission is a commit's self-report pending the orchestrator's verify —
/// see `State.submitted`); done/dropped/archived are finished or abandoned.
fn isRemaining(s: State) bool {
    return s == .open or s == .blocked or s == .claimed or s == .submitted;
}

/// The state mark alone (no decision logic): `Cli.markerFor` layers the decision `[?]` on top.
pub fn stateMarker(s: State) []const u8 {
    return switch (s) {
        .open => "[ ]",
        .done => "[x]",
        .blocked => "[~]",
        .dropped => "[-]",
        .archived => "[a]",
        // Both distinct from plain `open` on purpose — neither is work available
        // to pick up. The letters follow the state NAMES: TODO.md is regenerated
        // on every render, so unlike the wire token nothing persisted still
        // reads `[c]` as the pre-rename meaning.
        .claimed => "[c]",
        .submitted => "[s]",
    };
}

/// Sort children of a tree root by (arc-seq under that root, id) for a stable,
/// priority-ordered sibling list. Standalone so the `tree` root can reuse it.
fn sortByArcSeqThenId(cli: *Cli, arc: Ulid, items: []Ulid) !void {
    // Seqs are looked up once, fallibly, up front: a comparator cannot fail.
    const Keyed = struct {
        id: Ulid,
        seq: i64,
        fn less(_: void, x: @This(), y: @This()) bool {
            if (x.seq != y.seq) return x.seq < y.seq;
            return x.id.order(y.id) == .lt;
        }
    };
    const keyed = try cli.gpa.alloc(Keyed, items.len);
    defer cli.gpa.free(keyed);
    for (items, keyed) |id, *k| k.* = .{ .id = id, .seq = (try cli.store.arcSeq(id, arc)) orelse std.math.maxInt(i64) };
    std.sort.pdq(Keyed, keyed, {}, Keyed.less);
    for (keyed, items) |k, *it| it.* = k.id;
}
