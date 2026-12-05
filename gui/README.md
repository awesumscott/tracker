# trk-gui

A [prism](https://github.com/awesumscott/prism) front end over the trk store: one retained tree, presented
as a TUI (`--mode terminal`, the default; POSIX and the Windows console) or native Win32 widgets
(`--mode native`, Windows only). It finds the store the way `trk` does, by walking up from the cwd, or `--tree main|<path>`
(resolved by `trk_discover`'s `Trees`, as `trk --tree`).

```
zig build                                   # -> zig-out/bin/trk-gui
zig build run -- --mode native              # Windows
zig build -Dtarget=x86_64-windows-gnu       # cross-compile check
```

Rules:

- **Its own package**, so the root `zig build` stays std-only. trk comes from `..` (the `tracker`, `trk_cli` and
  `trk_discover` modules the root build exports); prism is pinned by URL + hash in `build.zig.zon`. Bump the pin
  with `zig fetch --save=prism git+https://github.com/awesumscott/prism#<commit>`.
- **Every read and write goes through `Cli.dispatch`** with `--json` where the verb offers it, exactly as
  `mcp.zig` does: one store open + load per call, never the `Store` API directly, so the GUI shows what the CLI
  and MCP show and its writes get the same validation, locking and stale-write refusals.
- **Browse-only for now**: the `Cli` runs with `read_only = true`.
- **Copy ID** (`src/copy.zig`): Ctrl+C on the task table or the arc tree puts the selected task's full id on the OS
  clipboard (prism's `clipboard` service: `CF_UNICODETEXT` natively, OSC 52 in a terminal) and the status line says
  `copied <id>`; a right-click, Menu key or Shift+F10 on a row opens a one-row "Copy ID" menu. So Ctrl+C is not a quit
  key (Esc quits). The terminal loop runs with mouse reporting on for the right-click. Natively only the table gets
  either (prism routes both for a `.table`; the SysTreeView32 has no hook yet).
- prism is GPL-3.0-only, so a distributed trk-gui binary is GPL-3.0-only.
