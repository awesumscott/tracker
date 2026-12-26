# trk — an in-repo issue tracker

A small, agent-first task tracker that lives **in your repo** as an append-only log and projects to a
generated `TODO.md`. Tasks are **nodes** wired by two edge kinds — a `needs` prerequisite (a DAG) and an
`in` arc membership — and the headline query, `next`, returns the prereqs-met *ready frontier*. It is
self-contained: one Zig host tool, no daemon, no database.

Why it exists: a flat prose backlog forgets prerequisites and goes stale. A real DAG makes "what's ready
to work on now" a query instead of a memory exercise, and the whole surface is explorable from the tool
itself (`trk <verb> --help`) — designed to be driven by agents as much as by humans.

## Install

`trk` needs only a [Zig](https://ziglang.org) toolchain and builds native for Linux, macOS, and Windows
(`trk.exe`, chosen automatically from the build target).

```
git clone <this-repo> trk && cd trk
zig build -Doptimize=safe            # -> zig-out/bin/trk
```

Install onto your PATH with Zig's built-in `--prefix` (installs to `<prefix>/bin`):

```
zig build --prefix ~/.local -Doptimize=safe        # Linux/macOS -> ~/.local/bin/trk
zig build --prefix C:\Tools -Doptimize=safe        # Windows     -> C:\Tools\bin\trk.exe
```

If your PATH directory is *flat* (no trailing `bin`), drop the binary straight in with `--prefix-exe-dir .`:

```
zig build --prefix <dir> --prefix-exe-dir . -Doptimize=safe   # -> <dir>/trk
```

Re-run the same command to redeploy after pulling changes. Run `zig build test` to run the host test suite. To check that everything, tests included, still compiles for Windows from another host, run `zig build -Dtarget=x86_64-windows-gnu` and `zig build test-compile -Dtarget=x86_64-windows-gnu`.

## Quick start

```
cd your-project
trk init                          # scaffold .tracker/ + config.json + a starter TODO.md
trk add "Add dark mode" --tag ui  # create a task (prints its id)
trk next                          # the ready frontier (prereqs met)
trk render                        # regenerate TODO.md (destination from .tracker/config.json)
```

`trk` finds `.tracker/` by walking up from the current directory (git-style), so it runs from any
subdirectory of a project. The walk stops at a linked git worktree's root (its `.git` is a plain file,
never a directory) — it never escapes a worktree into an enclosing repo's tracker, even when the
worktree has no `.tracker` of its own yet. Set `TRK_READONLY=1` in the environment to refuse every
mutating verb outright (a belt-and-suspenders guard for a dispatched agent's env, independent of
discovery).

`trk --tree main|<path> <verb> ...` (a global flag, before the verb) opens a specific checkout's store
instead: `main` is the main checkout of the repository containing the current directory, found from a
linked worktree's `.git` file with no git binary; `<path>` (relative to the current directory) must be the main checkout or one of its
registered linked worktrees, otherwise it is refused (exit 1; a tree with no `.tracker/` is exit 3). It is the same resolver as the MCP
server's `tree` argument, and `TRK_READONLY` still refuses mutating verbs under it.

## Model in one screen

- **Task** = a node with `id` (a ULID, minted once), `title`, `body`, `state`, `priority`, `tags`, doc-refs.
- **`A needs B`** — a prerequisite edge, forming a DAG. Cycles are rejected. `trk dep <needer> --needs <prereq>`.
- **`T in X`** — task `T` belongs to arc `X`. An **arc** is a task that's either **declared**
  (`trk arc <id>`, or `trk add --arc` — works even with zero members) or has ≥1 direct `in` member.
  `trk in <task> <arc>`. `trk list --no-arc` lists every task in no arc.
- **Decision** — an open question is its own node, not a tag or a note in a body: `trk decision "<q>"
  --from <raiser> --blocks <id>` files it and wires the work that waits on it (an ordinary `needs` edge).
  `trk rule <id> <ruling>` appends the answer and closes it, releasing what it blocked. A decision stays
  one once ruled; `trk list --decision --state open` is the sweep of what's still waiting on a call.
- **State** — `open` → `claimed` (the lease: taken, hidden from `next`) → `submitted` (completion pending
  verification) → `done` → `archived` (via `trk archive`, which graduates done tasks to changelog bullets
  and tombstones them), plus `blocked` (held) and `dropped` (won't-do). `trk release` returns leases: one, a
  named list, or all a holder has.
- **Held arc** — claiming an arc's *root* leases the whole arc's dispatch: members stay listed, marked with the
  holder, `next --unheld` leaves them out, and nobody else can claim one (`--despite-hold` overrides).
- **`next`** — the ready frontier: every `open` task whose prerequisites are all satisfied. An arc root
  is a container ("do the arc" = do its non-parked members): `next` holds it back until the members are
  finished, then surfaces it once as the close-out prompt — closing the root is what marks the goal
  complete and unblocks anything that `needs` the arc. Decisions never appear in `next` (a question isn't
  buildable work); when that withholds ready work, `next` says so and points at `trk list --decision`.
- **`.tracker/`** — the append-only `log.jsonl` (+ an optional compacted `snapshot.jsonl`). It union-merges
  on concurrent appends, so parallel workers on disjoint tasks can each close their own without conflict.
- **Short ids are frozen at mint time and never change.** `trk add` prints the full ULID, and every human
  projection displays a short id — for a task minted going forward, that short is set ONCE and stays
  identical across every future add/archive/compact. A task that predates this (every task minted before it
  shipped) still gets a *dynamically-computed* short that can move as the live id set changes; run
  `trk migrate-shorts` once to freeze those in place too (current values only — see its `--help`).
  `trk migrate-shorts --min <n>` is a one-time REPAIR that also LENGTHENS an already-frozen short below
  `n` chars (e.g. bring a repo's ids up to match what's already been written down elsewhere) — run it once,
  deliberately, since it changes existing ids. Any unique prefix resolves too, but a printed short always
  resolves to the task that printed it, even after later ids extend it.

## Commands

`add · dep · undep · in · unin · arc · decision · rule · migrate-arcs · migrate-shorts · migrate-decisions · state · release · edit · show · next · list · render · tree · log · stale · stale-rulings · lost-appends · provenance · lint · doc · compact · archive · tombstones · init · config · version · mcp-serve`

Every verb self-documents: `trk <verb> --help` (or `trk help <verb>`) prints its synopsis, flags, and an
example; bare `trk` prints the overview.

Exit codes: **0** answered; **1** the request was wrong (bad id, bad flag, ...) or a check verb
(`stale-rulings`, `lost-appends`, `provenance`, `lint`, `tombstones --verify`) found something; **2** `trk show` on an id that
`trk compact` graduated out of the store (record and final body printed, headed `COMPACTED`; see
`trk tombstones --help`); **3** trk could not operate: the store failed to load, `git` was unusable, `compact`'s
self-verify refused its own rewrite, or an I/O/memory failure. A caller can tell "no such id" (1) from "the tracker
is broken" (3) without reading stderr.

## MCP server

`trk mcp-serve` serves the same verbs as MCP tools over stdio, for agents that should call typed tools
instead of a shell. Register it in `.mcp.json`:

```json
{ "mcpServers": { "trk": { "command": "trk", "args": ["mcp-serve"] } } }
```

Every tool takes a required `tree`: `"main"`, or the path of one of the repository's linked git
worktrees — a lane's write lands in exactly the store it names. `show`/`list`/`next`/`tree`/`log`/`provenance` return
JSON. `init`, `config`, the `migrate-*` verbs, `stale-rulings` and `lost-appends` stay CLI-only. See `trk mcp-serve --help`.

A running server keeps the binary it started with: after reinstalling `trk`, reconnect the client, then confirm
with the MCP `version` tool (the shell `trk version` reports the new file, not the server). The server also notices
its own executable was replaced or removed and appends a note to every tool result until you reconnect.

A reply is bounded at 12 MiB: Claude Code disconnects a stdio server that writes 16 MB in one message. A call whose
answer would pass the bound is refused with an error naming the row count, the size and the arguments that narrow
it (`term`, `tag`, `limit`, `no_body`, ...), never truncated. On a large store that is the unfiltered `list`.

## Config

`.tracker/config.json` (written by `trk init`, changed one key at a time by `trk config set <key> <json>` /
`trk config unset <key>`) persists where `render`/`archive` write, so you don't pass `--out` every time:

```json
{ "render": { "out": "docs/TODO.md" }, "archive": { "out": null } }
```

`"render": { "brief": true }` makes `render` emit the outline form (each arc and task is its title plus a
one-line summary, the first line of its body; bodies stay behind `trk show <id>`). `trk render --brief` and
`--full` choose per call.

`render` truncates its target (a regenerated projection); `archive` **appends** under a `## YYYY-MM-DD`
heading (a changelog accumulates), so its target can safely be the changelog itself.

Precedence for the output path: explicit `--out` > config value > stdout. A repo with no config behaves
exactly as if the fields were unset.

A repo that owns more than one changelog — a main one next to a vendored library's own, say, each gated
by a different test suite — routes per task via `archive.routes`, keyed by tag:

```json
{ "archive": { "out": "docs/CHANGELOG.md", "routes": { "sublib": "vendor/sublib/CHANGELOG.md" } } }
```

A task carrying a routed tag graduates to that tag's path instead of `archive.out`; a task matching none
of the configured tags falls back to `archive.out` as before. An explicit `--out` overrides every route
(one file, full stop). A task matching more than one configured route is a hard error naming the task and
both routes — see [`docs/design.md`](docs/design.md).

Ruled decisions graduate too, with their ruling as the bullet body. `archive.decisions_out` sends them to
their own file — matched on the task being a decision, not on a tag — and falls back to the ordinary
destination when unset:

```json
{ "archive": { "out": "docs/CHANGELOG.md", "decisions_out": "docs/DECISIONS.md" } }
```

## Design

The full rationale — the two-edge data model, the `next` query, the state lifecycle, the union-merge model
for parallel writers, and the rejected alternatives — is in [`docs/design.md`](docs/design.md).

## License

GPL-3.0-or-later — see [`LICENSE`](LICENSE). Copyright (C) 2026 Scott Lowe.
