# BurinCore Platform Boundary

Shared BurinCore code should route platform-sensitive behavior through this
directory instead of reaching for Darwin, Linux, Windows, or macOS GUI
assumptions directly.

Use these helpers for the common ownership boundaries:

- `BurinPlatformPaths`: home/config paths, PATH separators, executable suffixes,
  and `.burin` path construction.
- `ExecutableResolver`: executable name normalization, PATH search, common
  developer tool directories, nvm glob expansion, and shell lookup commands.
- `ShellPathResolver`: the single source of truth for user shell selection,
  Harn `process.list_shells` metadata, and shell command invocation shape.
- `BurinLogger` and `MutexBox`: logging and synchronization backends.

If shared code needs a platform-specific behavior that is not represented here,
add a small facade here first and keep per-OS details behind it. `BurinApp` can
use AppKit/SwiftUI directly; BurinCore, the daemon, and the TUI should not grow
new hard-coded macOS paths or shell assumptions.
