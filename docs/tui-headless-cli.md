# TUI headless contracts

`burin headless` is the cross-platform batch surface for scripts, CI, and
power users. It emits JSON envelopes and avoids terminal UI rendering on stdout
so another program can consume it safely.

## Non-interactive runs

```sh
burin headless agent --task "Fix the failing auth test"
```

Self-hosted GitHub PR/comment triggers can materialize PR context locally with
the GitHub CLI before delegating to the same agent path. The reusable GitHub
Actions wrapper is documented in [Self-Hosted GitHub PR Agent](workflows/github-pr-agent.md).

```sh
burin headless agent \
  --from-pr https://github.com/owner/repo/pull/123 \
  --trigger-comment "@burin please repair the failing check" \
  --task "Repair the PR, push a branch, and comment with verification."
```

Headless agent runs are non-interactive. If the model calls `ask_user`, the host
returns a "no human present" best-effort sentinel instead of blocking on stdin,
so the model can continue with a documented assumption or surface the remaining
blocker in the final result.

Use `--from-issue` to load an issue's title, body, labels, state, and recent comments before the turn:

```sh
burin headless agent --from-issue owner/repo#123 --task "Fix the reported defect"
burin headless agent --dry-run --task https://github.com/owner/repo/issues/123
```

The reference accepts an issue URL, `owner/repo#number`, or a number in the current repository.
A task containing only an issue URL loads the same context automatically.
Text containing a URL alongside other words stays unchanged.
Issue context precedes your task text; long bodies and comments are truncated.
The output's `github_trigger` records the resolved issue and whether context was truncated.
GitHub CLI authentication and read failures stop the run before a model call.

Model controls use the same Harn-owned selection input as the interactive model
picker. `--thinking` enables extended thinking, while `--effort` accepts
`none`, `low`, `medium`, `high`, `xhigh`, or `max`. Omitting either flag leaves
that decision to the model catalog and Harn runtime.

```sh
burin headless agent --model gpt-6-luna --effort high \
  --task "Audit this change"
```

## Change a running task

Send an additional instruction with `session steer --text`. Add `--goal` to
replace the current task and retire its previous requirements. For a run started
with `--control-socket /tmp/burin-control.sock`:

```sh
burin headless session steer SESSION_ID --control-socket /tmp/burin-control.sock \
  --text "Explain the file without changing it." \
  --goal "Explain the file without further changes."
```

The instruction joins the run at its next safe point. Without `--goal`, the
current task stays in place. A declared `--control-events` steer carries the
same replacement as `"goal": {"objective": "Explain the file without further changes."}`.
The control receipt distinguishes a message that was inserted from one merely
sent. Saved goal observations report the replacement's new generation.

## Check access to a Python environment

From the project folder, check whether Burin can read the configuration of its
`.venv` Python environment:

```sh
burin headless sandbox probe --python-environment
```

This checks file access without starting Python or changing permissions. If
`.venv` links to a folder Burin cannot read, the notice names the folder and
gives a command to allow read access. You can also create the Python environment
inside the project folder. The check does not verify installed packages.

## Machine output

```sh
burin headless agent --task "Explain the test failure"
burin headless diagnose
burin headless diagnose imports
burin headless import opencode --dry-run
burin headless keys list
```

The Rust surface prints one JSON result object directly (pretty by default,
compact with `--print-json`). An `agent` result includes the task and session,
completion/terminal facts, final assistant text, usage, saved-conversation
paths, and two views of tool activity:

- `transcript` is the ordinary readable view. `assistant_messages` contains one
  visible message per provider iteration. `tool_calls` contains one row per
  logical action with `id`, `name`, final `status`, and optional `input`,
  `output`, or `error`.
- `tool_call_events` is the diagnostic lifecycle view. It preserves Harn's
  pending/progress/terminal frames and their wire-oriented
  `tool_name`/`raw_input`/`raw_output` fields.

Consumers answering “what did the agent do?” should use `transcript`; they do
not need to coalesce `tool_call_events`.

For Rust verification, inspect `compiler_wrapper_applications` for Harn's
observed command-preparation decisions. Each application names the program,
effective sandbox profile, resolved wrapper when available, working directory,
and decision reason. Repeated applications carry a count. These observations
don't prove that a command executed or hit a compiler cache; use the verifier's
terminal tool result to establish execution.

`capture_finished: false`, invalid observations, or omitted applications make
the report `incomplete`. A finished capture with no applications is
`not_observed`, rather than proof that no wrapper was configured.
`build_preflight.compiler_cache.state: configuration_preserved` means the
preflight left compiler-wrapper settings unchanged. Read
`build_preflight.compiler_wrapper.state` for probe readiness. Neither field
claims that a later verification used a cache.

`reasoning_effort` names the requested level and its source, then projects
Harn's per-call receipts from the linked run record. Each call carries its
identity, role, resolved effort, and actual provider-wire field and value.
Preparation includes task classification and structured-output repairs.
`calls: null` means unreported. `calls: []` means a measured zero only when
`gaps` is empty. Inspect `gaps` before treating an empty list as proof that no
provider call occurred; `receipt_limit_exceeded` means some receipts were not
retained.

`usage.cost_and_token_coverage` is `iteration_events_only`: token totals sum
top-level iteration events, and cost is the latest cumulative cost observed in
those events. Calls without a later iteration event can be absent from the
summary. The linked Harn run record carries the full recorded run's usage.
When live provider ledgers are available, final `usage.total_known_cost_usd`
includes their priced calls across queued parent runs and delegated sessions.
`usage.total_cost_usd` is null when price or lineage is uncertain.
`usage.total_cost_coverage` is `live_provider_ledger`, and
`usage.total_provider_calls` counts the observed physical calls, including
preparation and final checks. Saved root-session usage excludes delegated calls.

Without a live ledger, recorded usage covers the latest invocation:
`latest_run_record`, or `latest_run_record_and_delegated_iteration_events` when
delegated iteration costs are included. If neither source is available, this
field is absent and the totals retain iteration coverage. Background learning
and other executions can spend separately; these summaries are not invoices.
The TUI's `/stats` view declares the same narrower coverage for its displayed
costs and tokens.

`pipeline_root.root` identifies the selected pipeline tree. Installed app
resources run from a private package directory so imports can use the bundled
locked connectors without changing the signed app. In that case,
`pipeline_root.runtime_package` records both the original `source_root` and
the private `executed_root`; `root` names the latter. This reports resource
selection, not an attestation of every loaded module.

`context_assembly` answers a different question: what reached the model. It is
the pipeline's own census of the assembled prompt, carried through untouched.

- `guidance_files` lists each project instruction file the walk found, by the
  path the model sees, with its size in characters and whether the Project
  Rules budget actually delivered it. A file with `"delivered": false` was
  found and then dropped, so it is not in the prompt. `scope` is `user` for
  the host user's personal guidance and `workspace` otherwise. `skipped` names
  a policy that withheld a found file; `review_workspace_only` marks personal
  guidance that a review never reads.
- `guidance_files_found` is the walk's own count. An empty list with a count of
  zero means the workspace has no instruction files; an empty list with a
  non-zero count would mean the renderer stopped reporting one it dropped.
- `layers` gives each context layer's size and estimated tokens, and
  `system_prompt_chars` the assembled total.
- `tool_catalog` counts the tools and skills offered on the turn.

Sizes only, never bodies: this envelope is printed to stdout and is not a
private prompt channel. The field is `null` when no turn published a census,
which is what an older binary also produces.

Each settled `agent` run also saves one Harn run record and links it to the
session. This is part of command success: if the session or run record cannot
be saved, the command fails instead of printing a result that cannot be checked
later. You can pass the returned session id straight to `sessions inspect`,
`report`, `review`, or `export`.

The final envelope reads budget facts from that finalized record.
`adaptive_budget` includes the opening grant, maximum, final limit, extensions,
and decisions. `budget_decisions_source` distinguishes a measured decision
array, including `[]`, from a missing, unreadable, mismatched, or unreported
record. `budget_ending_ceiling` names Harn's reason when a budget ended the loop;
it is `null` for another ending. These fields do not change the run's outcome.

Use `--llm-mock-record <path.jsonl>` to capture live provider responses for a
later `--llm-mock` replay. Burin writes the file only after it captures at least
one provider response. A run that captures nothing fails with a clear error and
does not leave an empty fixture that looks valid.

## Exit codes

The exit codes are listed in the
[CLI reference](headless-cli-reference.md#exit-codes), which is generated from
the binary's own constants.

## Resume

`burin headless agent` runs one local task and exits; it has no flag that
restores a previous run. Resume a local saved conversation through the
interactive product:

```sh
burin --continue              # resume the most recent session
burin --continue <session-id> # resume a specific saved session
```

To pick a session id first, list them with `burin headless sessions list`. To
make a headless run revertible instead of resumable, pass `--checkpoint`, which
takes a hidden Git snapshot before the run so the whole run can be undone.

To undo that run, use its returned `git_checkpoint.id`. Preview the restore
before confirming it with the returned working-tree hash:

```sh
burin headless checkpoint revert <checkpoint-id>
burin headless checkpoint revert <checkpoint-id> --confirm --expect-tree <observed-tree>
```

If files change after the preview, the restore refuses and you must preview
again. The result names the restored paths and a `safety_checkpoint_id` that
can undo the restore itself. `checkpoint create` saves the current tree;
`checkpoint list` inspects snapshots without migrating or deleting them. Creating
or restoring a checkpoint performs retention cleanup. These commands preserve
your Git branch and staged index, and are unavailable with `--workspace-as-data`.
Capture and restore exclude `.burin` application state, `.harn` runtime state,
and `.harn-runs` receipts even if tracked or allowed by a custom ignore file.
The source file `.harn/fleet-projections.toml` follows normal Git source selection
and remains recoverable.

Each confirmed restore writes one receipt to `.burin/receipts/mutations.ndjson`
with before and after observations for every planned source path, plus the safety
checkpoint metadata. A failed restore records which paths changed and which did
not. A path discovered after writing has an explicitly unknown before-state.
Preview and refused confirmations write no receipt.

A session on an ACP server has a separate remote lifecycle. Its controller can run
`burin headless session resume <session-id> --acp-url <ws-url>`; that command
fails unless `session/load` names the durable checkpoint it restored. See
[Control a session on an ACP server](#control-a-session-on-an-acp-server).

## Sessions

```sh
burin headless sessions list
burin headless sessions inspect <session-id>
```

`sessions list` and `sessions inspect` read Burin's saved conversation registry
for the selected project. Direct headless runs create a Harn run record when
they settle. `inspect` includes that path only after the file exists, plus
transcript counts, token usage, spend, and pending plan metadata.

Interactive sessions save conversation events as they happen. Reporting, review,
and export generate the derived run record from the saved session when requested;
quitting does not wait for report generation. A report requested by session id
refreshes its run record to include the latest turn.

The interactive `/sessions` picker restores accepted sessions from Harn's
typed deterministic recap. Burin presents the recap's prompt turns, tools,
plans, progress, terminal facts, and explicit incomplete state without
regrouping raw replay events. Buffered `session/update` replay remains the
compatibility fallback for runtimes older than Harn 0.10.120 or a recap that is
explicitly unavailable. Remove that fallback when Burin's minimum supported
Harn runtime advances beyond 0.10.120.

### Inspect and review a run

Start with the saved session id returned by `sessions list`. Create one
deterministic report before reading raw JSONL or SQLite files:

```sh
burin headless sessions report <session-id> \
  --events-db .harn/events.sqlite > run-report.json
```

The report correlates the root and delegated runs, lifecycle and timing,
public assistant output, checks, usage, cache reads, and evidence coverage. It
also hashes its inputs and says when evidence is missing or truncated. Report
generation does not call a model.

When a short model-written assessment is useful, review the same session with
an explicit rubric:

```sh
burin headless sessions review <session-id> \
  --events-db .harn/events.sqlite \
  --rubric review-rubric.md \
  --model <model> > run-review.json
```

Both commands also accept a run-record JSON path. `sessions review` delegates
the run record directly to Harn's reviewer; Burin does not parse or summarize
it. If a report already exists, pass it to
`./scripts/harnw runs review --report <path>`. The review cites JSON Pointers
into the full report and records its model, usage, cost, source hash, and any
evidence omitted from the model prompt. Treat the run report as facts and the
run review as judgment.

Use the `burin-harness-debugger` MCP tools only for Burin-specific eval
questions such as trial verdicts, feature firing, and replay. Use raw
`llm_transcript.jsonl`, event JSONL, or `.harn/events.sqlite` only when the run
report names a gap or you are debugging the reporting machinery itself. OTLP
traces remain the right surface for a live span waterfall; see
[Local trace flamegraphs](observability-local-sink.md).

Portable Harn session bundles are exported by the Harn runtime and include a
machine-readable receipt for replay/support workflows:

```sh
burin headless sessions redaction-preview <session-id-or-run-record.json>
burin headless sessions export <session-id-or-run-record.json> \
  --out support.bundle.json \
  --mode sanitized
burin headless sessions validate support.bundle.json
burin headless sessions import support.bundle.json
```

Export modes:

- `sanitized` (default): redacts local paths, secret markers, and other
  sensitive fields before writing the bundle.
- `local`: preserves local-only data for moving work between trusted machines.
- `replay-only`: keeps the minimum replay receipt without the full local
  transcript payload.

`redaction-preview` is a dry-run of that same sanitizer: for a run record it
runs sanitized export without writing a file. For an already-sanitized bundle
it returns the bundle unchanged so preview-of-export is a no-op and every
blanked field stays in `redaction.entries`. `validate` delegates to
`harn session validate --json`. `import` delegates to `harn session import` and
returns the imported run-record path.

## Local history retention

A project's local record lives in `.harn/session-store.sqlite` (sessions, tool
calls, and untruncated tool results) and under `.burin/` (spooled tool results,
edit diffs, and prompt history). Every interactive or headless session start
applies the retention window from `tui.history.retentionDays` in
`~/.burin/config.json` (default 30; `0` keeps everything). A session is removed
once neither it nor any session it started or was forked with has been used
within the window. Spooled results, diffs, and logs go by when they were written,
even if their session stays. The run writes a receipt
to `.burin/history-retention-receipt.json`. The receipt distinguishes a sweep
that removed something, a sweep with nothing old enough, and a disabled window.

```sh
burin headless sessions retention            # show the window and last receipt
burin headless sessions retention 14         # keep two weeks
burin headless sessions retention forever    # keep everything
burin headless sessions sweep                # apply the window now
burin headless sessions sweep --keep <id>     # the same, but keep this session
burin headless sessions clear --yes          # forget this project's history
```

`sessions clear` removes every saved session of the project, with its tool
results, diffs, conversation logs, pasted text and images, refused edits, notes
typed with `/feedback`, and prompt history. It refuses without `--yes`.
Checkpoints stay, so files can still be restored. Files Burin did not write also
stay, and the result names their folder. A conversation that is open in another
terminal window stays; one that is open in the Mac app goes too. While a reply
is running anywhere in the project, nothing is removed.

The interactive TUI exposes the same actions as `/retention [keep
<days|forever> | sweep | clear confirm]`, where `clear` leaves the conversation
that is currently open. Files that carry its id stay. Tool results, diffs, logs,
pastes, images, and refused edits do not say which conversation they belong to,
so those changed since it began stay too, and the result names their folder.

## Subagents

The interactive TUI opens the same control surface with `/subagents`. Scripts
use the JSON-envelope headless form:

```sh
burin headless subagents list --status running
burin headless subagents list --status suspended --session <session-id>
burin headless subagents pause <handle> --reason "waiting on review"
burin headless subagents resume <handle> --input '{"answer":"continue"}'
burin headless subagents resume <handle> --no-continue-transcript
burin headless subagents cancel <handle>
burin headless subagents inspect <handle>
```

`list` returns the Harn worker-registry records under `payload.workers`.
`pause`, `resume`, `cancel`, and `inspect` route through the same
`subagents/*.harn` pipelines as the TUI modal, so TUI and headless callers
share the `__host_worker_*` bridge primitives.

## Control a session on an ACP server

Burin starts no server of its own. `burin headless session` and `burin --acp-url`
connect to an ACP server over WebSocket, for example one started with
`harn serve acp --transport websocket`.

Start a session and its first turn. The command stays attached as the session's
owner until that turn settles, and then reports the prompt result.

```sh
burin headless session start \
  --acp-url ws://127.0.0.1:8789/acp \
  --task "Implement the parser change"
```

Use a second terminal to inspect or control the same session while it runs:

```sh
burin headless session status <session-id> --acp-url ws://127.0.0.1:8789/acp
burin headless session steer <session-id> --acp-url ws://127.0.0.1:8789/acp \
  --text "Keep the public API unchanged"
burin headless session stop <session-id> --acp-url ws://127.0.0.1:8789/acp
burin headless session resume <session-id> --acp-url ws://127.0.0.1:8789/acp
```

`steer` and `stop` first attach that connection as a controller of the named
session. A stop receipt says `delivery: "sent"`; acceptance is visible on the
owner command when its prompt result reports `stopReason: "cancelled"`.
`resume` refuses to report success unless `session/load` names the durable
checkpoint it restored. Pass `--api-key` to every command when the server
requires authentication.

## Permissions

```sh
burin headless agent --approve prompt-writes --task "Apply the migration"
burin headless permissions list
burin headless permissions explain --tool edit --path Sources/App.swift
```

`--approve` accepts `auto`, `auto-review`, `auto-edit`, `prompt`,
`prompt-writes`, or `never` and is translated into Harn's `approval_policy` and
`approval_resolver` for the run. The `permissions`
subcommand reads and edits the same user/workspace policy layers documented in
[`permission-policy.md`](permission-policy.md). A headless run has no way to ask
a person, and no approval bridge exists, so under `--approve prompt`,
`prompt-writes`, or `auto-edit` a rule that evaluates to `ask` fails closed.

`permissions explain --path` evaluates the workspace boundary against the
project root, so a path outside the workspace with no external root reports the
run's own `deny`. The answer's `gates` field names the gates it did not
evaluate (the run tool's command-text guards and the OS sandbox); an `allow`
does not predict them.

Headless defaults to `--approve auto` and is unaffected by the interactive
default. `auto-review` is the rung the TUI and the IDE start in. Headlessly it
has the reviewer answer each ask and refuses what the reviewer declines, since
nobody is behind it. `auto-edit` headlessly selects the same rule set and then
has nobody to answer the asks it produces.

## Diagnostics

```sh
burin headless diagnose
burin headless diagnose imports
```

`diagnose` reports selected model/provider resolution, workspace-service
reachability, provider key sources, and MCP config files. Missing provider keys
include the matching `burin headless keys set <provider> <key>` command.

`diagnose imports` reports compatible OpenCode, Claude Code, `.agents`, and MCP
assets without writing files. `burin headless import opencode --dry-run`
previews the non-destructive OpenCode import plan; omit `--dry-run` to write
generated Harn skills and Burin config. See [`imports.md`](imports.md).

## Skills

```sh
burin headless import claude --dry-run
burin headless learn status
harn skill list --json
harn skill get <name> --full --json
```

The interactive TUI's `/skill run <name> [args...]` is a prompt-turn shortcut.
Headless runs stay non-interactive: import compatible project skills with
`burin headless import`, inspect learned skill proposals with
`burin headless learn`, and browse the canonical Harn skill corpus with
`harn skill list/get`.
