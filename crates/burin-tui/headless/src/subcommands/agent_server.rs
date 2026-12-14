//! `serve` + `attach` headless subcommands — the local-agent-server
//! HTTP/discovery subsystem (#1379).
//!
//! A Rust port of `tui/src/local-agent-server/*`. These are the last two
//! subcommands that were `ImplStatus::Stub`.
//!
//! - **`serve`** builds a [`ServerPlan`] (mirroring `plan.ts` + `bind.ts`),
//!   writes a project-local discovery handle to
//!   `<project>/.burin/local-agent-server.json` (mirroring `discovery.ts`), then
//!   spawns `harn serve api --bind <bind> [--public-url] [--api-key] <pipeline>`
//!   as a long-lived child process (mirroring `runner.ts`). Signals are
//!   forwarded to the child and the discovery handle is removed on exit. The TS
//!   surface also stands up an optional browser-console proxy (`web-server.ts`);
//!   that richer console is **deferred** here — `serve` runs API-only, which is
//!   exactly the TS `--no-web` path. `--dry-run`/`--json` parity is preserved.
//!
//! - **`attach`** is the HTTP client: it resolves a base URL (positional/`--url`
//!   or the discovery handle), GETs the Harn Agents API discovery/health/list
//!   endpoints, and assembles a [`LocalAgentAttachSummary`]
//!   (mirroring `attach.ts` + `attach-http.ts`). With `--task` it creates a
//!   workspace + session + task and optionally `--wait`s for a terminal status.
//!   The shared client lives in `burin-tui-util` so the interactive TUI and
//!   headless surface stay in lockstep.
//!
//! Output parity: the TS surface wrapped emits in an NDJSON envelope; here both
//! handlers own their own stdout/stderr and return a process exit code directly
//! (serve prints a startup banner / metadata only after the child is
//! listening, then blocks; attach prints the summary then exits). Usage
//! errors map to exit 2, matching the TS `runLocalAgent*CLI` catch arms.

use crate::output::print_value;

include!("agent_server/serve.rs");
include!("agent_server/attach.rs");
include!("agent_server/util.rs");
