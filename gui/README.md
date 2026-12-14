# trk-gui

A [prism](https://github.com/awesumscott/prism) front end over the trk store: one retained tree, presented
as a TUI (`--mode terminal`, the default; POSIX and the Windows console) or native Win32 widgets
(`--mode native`, Windows only). It finds the store the way `trk` does, by walking up from the cwd, or `--tree main|<path>`
(resolved by `trk_discover`'s `Trees`, as `trk --tree`).

```
zig build                                   # -> zig-out/bin/trk-gui
zig build run -- --mode native              # Windows
zig build run -- --mouse                    # terminal mouse reporting (see below)
zig build -Dtarget=x86_64-windows-gnu       # cross-compile check
```

Rules:

- **Its own package**, so the root `zig build` stays std-only. trk comes from `..` (the `tracker`, `trk_cli` and
  `trk_discover` modules the root build exports); prism is pinned by URL + hash in `build.zig.zon`. Bump the pin
  with `zig fetch --save=prism git+https://github.com/awesumscott/prism#<commit>`.
- **Every read and write goes through `Cli.dispatch`** with `--json` where the verb offers it, exactly as
  `mcp.zig` does: one store open + load per call, never the `Store` API directly, so the GUI shows what the CLI
  and MCP show and its writes get the same validation, locking and stale-write refusals.
- **Failures are reported, not shown as refusals.** A verb's own refusal (a `CliError`) keeps the rows and says why in
  the status line. A store that will not load, or any other error out of dispatch (out of memory, I/O), is an error
  from the refresh, so the watcher backs off and retries instead of committing the change unseen. A store that fails to load at
  startup does not close the window: the views open empty with the failure in the status line (and the detail pane's
  note, and the arc tree's status when shown), and the watcher's baseline stays uncommitted so its first poll loads
  the store once it can. A filter value
  starting with `-` is refused in the GUI (the Cli would route `-h` to help and has no `--flag=value` form for the filter flags; `--tree=` is the one flag that has it).
- **Double-buffered views** (`double_arena.zig`): the list rows, the detail pane and the arc tree each build into a
  `DoubleArena`'s back arena and `commit` only once the control holds the new memory; `abort` (an `errdefer`) leaves the
  front live and puts a control's captured allocator back. The watcher takes its baseline in `Watcher.init`, before the
  first load, and also watches `config.json`; store file names come from `tracker.store`.
- **Browse-only for now**: the `Cli` runs with `read_only = true`.
- **Mouse** is off in the terminal projection; `--mouse` turns reporting on. Reporting takes the terminal's own text
  selection (and quick-edit on a Windows console), which is how text is copied out of the detail pane, so it is opt-in.
  Natively the mouse always works.
- **Split keys** (terminal only; the dividers are not Tab stops): Ctrl+Up / Ctrl+Down move the list/detail divider,
  Ctrl+Alt+Up / Ctrl+Alt+Down the body/edges one, with the panes' minimum sizes held. They are modified arrows, which
  prism's terminal decoder delivers as key edges (`Options.on_key_edge`, host-first, so no focused control sees them;
  the Windows console goes through the same decoder). Ctrl- or Alt-modified arrows, page keys and Home/End are not row or scroll keys (prism's rule):
  only plain or Shift ones are, so the table, tree, edges and body decline them. Alt+arrow is Windows Terminal's pane focus, Alt+Shift a Windows
  layout switch, Ctrl+Shift+arrow scrolls in Windows Terminal and Konsole, so those are avoided; Ctrl+Alt+arrow is a
  workspace switch under some Linux desktops and Intel graphics' screen-rotate hotkey on some Windows machines, which then never reach the terminal; VS Code's integrated terminal binds Ctrl+Up / Ctrl+Down (shell integration's scrollToPreviousCommand / scrollToNextCommand), so that nudge does not arrive there unless those keybindings are removed; on a Windows console the body/edges chord needs the LEFT Alt (prism's `winKeySeq` reads Right-Alt+Left-Ctrl as AltGr and drops both). Natively there is no host key
  hook in prism (`Options.on_keystroke` and `Options.on_key_edge` reach no native window, whose children keep their own
  keyboard): the sash is dragged.
- **Copy ID** (`src/copy.zig`): Ctrl+C (exactly Ctrl) on the task table or the arc tree puts the selected task's full id on the OS
  clipboard (prism's `clipboard` service) and the status line says what happened; the Menu key, Shift+F10 or a
  right-click (terminal: `--mouse`) on a row opens a one-row "Copy ID" menu, natively on both the table and the tree
  (`TreeView.on_context`). Ctrl+C is not a quit key (Esc quits). The menu closes on Escape, on a fired row (a click
  works under `--mouse`) and, under `--mouse`, on a press outside it (prism's `dismiss_on_outside` flag); trk-gui
  adds closing when the selected row changes, on a tab change, on any resize, or when the row vanishes in a refresh.
- **OSC 52**: in a terminal the copy is an escape sequence the terminal may drop (legacy conhost, tmux without
  `set-clipboard`), and prism reports it as `Result.sent`, so the status line says `sent <id> to the terminal
  clipboard (OSC 52)`, never `copied`. Natively (`Result.ok`, confirmed) it says `copied <id>`.
- prism is GPL-3.0-only, so a distributed trk-gui binary is GPL-3.0-only.
