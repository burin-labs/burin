# Permission Policy

Burin passes a merged Harn `approval_policy` into every agent loop. Harn owns
policy evaluation and returns a normalized `policyDecision` receipt when it asks
the host for permission. Burin owns local policy storage, approval prompts, and
durable approval memory across the IDE, TUI, and headless surfaces.

Native permission callbacks call the same Rust evaluator synchronously through
the generated host-core binding. No provider key, Keychain access, child
process, or model review is needed. Invalid input or unavailable evaluation
refuses permission with an explicit error. Diagnostic decisions retain Harn's
`harn.permission_policy_decision.v1` receipt, including its reason and matched
rule. An unmatched rule is Harn's default allow; it does not count as remembered
human consent when Harn has already asked the native host a question.

## Policy Files

Rules are stored as JSON:

- User layer: `~/.burin/permission-policy.json`
- Workspace layer: `<project>/.burin/permission-policy.json`

Workspace rules are shared with the project. User rules stay local to the
machine. If a policy file contains `"managed": true` or `"locked": true`, Burin
will still read it but local edits fail clearly.

If a policy file cannot be read or contains invalid JSON or rule shapes, Burin
leaves its bytes untouched and denies tool calls until you fix or remove it.
Fields the pinned Harn policy engine does not recognize are invalid too, so a
newer surface cannot silently broaden or erase a rule when an older surface
rewrites the file. Extension-scoped approvals therefore continue to ask until
the shared engine supports the `extension_id` matcher.
`permissions list` and `permissions validate` report the file path and the
parse or schema error; the macOS permissions settings show the same diagnostic.
A missing file is different: it starts as an empty version 1 policy when you
first save a rule.

The IDE, TUI, and headless commands use one Rust policy writer. Each mutation
locks the policy document's permanent sibling `.lock` file before reading the
latest document. It retains the lock through the rule change, durable JSON
replacement, and mutation receipt. A concurrent edit cannot restore a rule from a
snapshot taken before another process revoked it. Do not remove the lock file
while Burin is running. An explicit whole-layer import still replaces that
layer with the supplied document.

## Approval modes and the default

An approval mode is an overlay merged into the policy document before Harn
evaluates it. There are four:

| Mode | Rules it adds |
| --- | --- |
| `auto` | none |
| `auto-edit` | allow side effects `read_only`, `workspace_write`; ask on side effect `none`; ask on side effects `process_exec`, `network`, `desktop_control`; ask on tools `delete*`, `move`, `run`, `web_*` |
| `prompt` | ask on `tool: "*"` |
| `prompt-writes` | ask on every mutating side effect, plus ask on tools `edit`, `write*`, `patch*`, `delete*`, `move`, `run`, `web_*` |

`auto-edit` is the default tier on the IDE and the TUI, the two surfaces where a
person is present to answer. Reading and editing inside the workspace run
without a prompt; running commands, reaching the network, controlling the
desktop, deleting, and moving still ask.

Who answers those asks is a separate setting, the resolver. The default rung,
`auto-review`, pairs the `auto-edit` tier with Harn's approval reviewer: a
reviewer model answers each ask first. Harn leaves a call the reviewer declines
at `ask` and sends it on to the host, so on the IDE and the TUI a person decides
it. Choosing the `auto-edit` rung keeps the tier and puts every ask to the
person directly.

Harn takes the strongest matching candidate (deny beats ask beats allow) and
allows a call that matched *nothing*. This tier therefore states its safe set
positively rather than relying on that fallback, and states it by declared side
effect rather than by tool name, so every call it lets through carries a matched
rule id instead of `default_allow`. A wildcard `ask` would not work as a
backstop here: being the strongest action, it would outrank the allow and turn
the tier into `prompt`.

The residue that fallback used to open is the `none` row above. A tool with no
entry in Harn's `tool_annotations` — every MCP tool, and any tool a script
mounts at runtime — declares no side effect, so no rule could name it and it
ran unasked. Absence is normalized to the explicit level `none` at the seam that
owns the request shape, and this tier asks about it. That also means a tool
cannot inherit the exemption by borrowing a safe name: an `edit` arriving with
no declared side effect asks.

The guards below still refuse ahead of any rule.

Headless keeps `auto` as its default, because a headless run cannot obtain a
human answer and any mode that produces an `ask` fails closed. Both answers have
one owner each: `DEFAULT_INTERACTIVE_APPROVAL_MODE` and
`DEFAULT_HEADLESS_APPROVAL_RUNG` in
`crates/burin-tui/permissions/src/permission_policy/model.rs`, with the default
rung in `DEFAULT_INTERACTIVE_APPROVAL_RUNG` beside the ladder. They are projected
onto Swift through `PermissionApprovalMode.interactiveDefault` and
`PermissionApprovalResolver.interactiveDefault` and held to them by the
shared vocabulary fixture `Sources/BurinCore/Resources/approval-policy-vocabulary.fixture.json`.

`permissions list --layer effective` and `permissions explain` report under
`auto-edit` when `--approval-mode` is not given, and echo the mode they used in
the `approval_mode` field. They previously defaulted to `auto`, so an unflagged
`explain` answered under the most permissive rule set the product has — in the
one command a user runs to find out why something was refused.

No mode lifts the two default guards. A path Harn classifies as sensitive
(`.env` and its neighbours) and a path outside the workspace with no external
root allowing it are both denied before any rule is consulted.

### What a path rule covers

Path rules cover Burin's file tools, under every argument name a tool accepts
for a path. They also cover the text Burin puts into a prompt by itself, such as
file descriptions and the project overview: a protected file appears there by
name only. When the rules change, Burin throws its saved descriptions and scan
of the project away and builds them again.

Programs started by a shell command aren't covered. They can read and write any
file the sandbox lets them reach.

`permissions explain --path <path>` runs that boundary guard the way a live
call does: the path is classified against the project root by Harn, and a path
outside the workspace reports `deny` with the same `default_external_path`
source and reason the run would. Every `explain` answer also carries a `gates`
list naming the one gate it evaluated (`approval_policy`) and the gates a live
call is additionally screened by — the run tool's command-text guards
(`command_policy`, `destructive_command`, `credential_exfil`, `egress_policy`) and the OS `sandbox` — which it cannot run outside a turn.
An `allow` from `explain` is a statement about the approval policy, not a
prediction for those gates.

## Workspace Trust

A folder you have not trusted is read-only: a built-in layer denies every tool
whose side effect is `workspace_write`, `process_exec`, `network`, or
`desktop_control`, and the workspace policy layer is ignored entirely so a
project cannot grant itself permissions. Trust decisions live in
`~/.burin/workspace-trust.json`, keyed by a hash of the resolved project path.

The IDE and terminal share one transaction writer. Each change reads the latest
ledger under a cross-process lock and publishes a complete, owner-only document.
Updating one folder preserves other folders' decisions, provenance, and unknown
stored fields. A malformed existing ledger is left intact and prevents a new
decision; a failed native write returns no successful trust record.
The same owner resolves folder identities for native reads and writes, including
existing decisions recorded under another spelling of the same physical path.
Conflicting alias records remain untrusted until an explicit new decision.
A grant recorded under a noncanonical identity requires confirmation again;
resolving a changed alias cannot transfer its old authority to another folder.
Inherited restrictions remain bound to the parent's verified physical identity.
Confirming a decision stores that physical parent path; an unverifiable parent
refuses the grant without rewriting the record. Forgetting the old record and
granting again makes a new explicit decision without that recorded lineage.

The one folder trusted without being asked is the assistant's private workspace
under `~/.burin/assistant-workspace`. Burin creates it empty and private, so
there is no third-party content for trust to gate, and no folder the user could
have trusted before the session that creates it. A directory named by
`BURIN_ASSISTANT_WORKSPACE` is a folder the user chose and gets no such
standing; recording it as `untrusted` also overrides the default.

### Derived trust

When Burin creates a directory for you out of one you already trust, or opens a
linked Git worktree you created from a trusted main checkout, it records a trust
entry for the new directory and says where the trust came from. The latter is
discovered once at session open, not recomputed for each tool call.

A worktree is a different path than the checkout, so the checkout's exact-path
trust decision does not cover it. A linked worktree created by you is detected
when you open it; a worktree created by Burin is recorded at creation.

The grant is narrow on purpose:

- The parent must already be trusted. Burin never derives trust from a folder
  you have not trusted, or one you marked untrusted.
- An existing decision always wins. If you revoke trust for a path, Burin does
  not re-grant it the next time it creates the same directory.
- It is an ordinary ledger entry, not a hidden exception, carrying the folder it
  descended from and the operation that produced it. `permissions trust --show`
  lists it and `permissions trust --forget` removes it.

A linked worktree of an untrusted checkout stays untrusted. A worktree-local
`.burin/permission-policy.json` adds its restrictions to the source checkout's
policy. Workspace policies can carry `ask`
and `deny`, but never inherit `allow` grants. Sandbox configuration is
machine-wide, and its writable root already follows the current worktree. A
repository may declare only registry-named sandbox grants
(`crates/burin-tui/ENV.md`, "Local sandbox policy").

Set `permissions.inheritWorktreeTrust` to `false` in `~/.burin/config.json` to
require a separate trust decision for every linked worktree. The default is
`true`; a malformed value disables inheritance until corrected.

### Wildcard rules and trust

A rule that wildcards an *identity* field — `tool`, `tool_kind`, `command`,
`command_identity`, `env_mode`, `mcp_server`, `mcp_tool`, `method`, or
`capability` — grants blanket authority over that dimension. `allow` rules of
that shape are honored only in a trusted workspace by default. The level lives
in `~/.burin/config.json`:

```json
{
  "permissions": {
    "wildcardRules": "trustedOnly"
  }
}
```

| level | wildcard `allow` rules are honored |
| --- | --- |
| `never` | not at all, in any workspace |
| `trustedOnly` | only when the workspace is trusted (the default) |
| `always` | wherever they are written |

Only `allow` is gated. A wildcard `ask` is how prompt mode is built, and a
wildcard `deny` only ever narrows, so gating either would let this setting widen
access instead of restricting it. Wildcards on *location* fields (`path`, `url`,
`domain`) are untouched — scoping a rule to a subtree is the normal way to write
one.

A rule the level rejects is removed while the layers are merged, so every reader
sees the same document: Harn's evaluator, `permissions list`, `permissions
explain`, and the IDE cannot give different answers about it.

## Commands

Interactive TUI:

```sh
/permissions list
/permissions explain --tool edit --path Sources/App.swift --side-effect workspace_write
/permissions add deny --path "**/.env*" --reason "Secrets stay out of agent edits"
/permissions remove deny-env
```

Headless:

```sh
burin headless permissions list
burin headless permissions add allow --tool read --path "Sources/**"
burin headless permissions import-opencode --dry-run
burin headless agent --approve prompt-writes --task "Update docs"
```

### Read-only directories outside the workspace

The agent reads only its workspace by default. To let it read one directory
outside it, for example an example project or a fixture another task needs,
declare that directory as a read root:

```sh
burin headless permissions add-read-root ~/projects/burin-examples
burin headless permissions remove-read-root ~/projects/burin-examples
```

The command stores the canonical path in `external_roots` of the user policy
(`~/.burin/permission-policy.json`), so it applies in every workspace. A
project's own `.burin/permission-policy.json` cannot declare one: a checkout
must not grant itself reach outside itself.

One declaration opens the directory to every read path at once: `look`,
`search`, and the commands `run` starts, under the confined default profile.
Nothing under it can be written. The effective policy carries a generated
`external-root-read-only:<dir>` deny rule for writes there, so
`permissions explain --side-effect workspace_write` answers `deny` the way the
live call does. The run's `sandbox_policy` receipt lists the roots under
`read.external_read_roots`.

A root must be an absolute directory. The filesystem root, top-level system
directories such as `/usr` or `/tmp`, your home directory itself, and paths with
glob characters are refused. `permissions validate` lists any hand-edited root
the policy ignores for that reason.

Burin's own folder (`~/.burin`) can't be a root either. The assistant's file
tools, search and edits can't use it, whatever the rules say. They can read
skills, personal instructions and installed pipelines there, and change nothing.
A project that Burin keeps in its folder, such as a worker's checkout, opens
only itself.

Approval prompts support one-shot approval, session approval, workspace rule
memory, and deny-pattern memory. Remembered workspace rules are evaluated before
prompting, but they never bypass deterministic host guards such as disabled MCP
servers or runtime write fences.

When Harn requests permission for a composition child binding, Burin renders the
child scope instead of asking for blanket permission to "run code." Prompts and
new native session and persistent approvals use Harn's capture of the entire
argument object, canonical workspace and tool annotations. The stored matcher
contains an opaque invocation fingerprint rather than raw arguments. Changing
another resource, argument or tool side effect requires a fresh decision.
Historical display receipts do not supply authority. Previously stored literal
commands use Harn's literal identity mode: a `*` stays literal, and appended
shell text does not match. Authored resource patterns retain their glob behavior.

A non-interactive run cannot reach a person. There is no approval bridge —
nothing in Burin posts a permission request anywhere — so when a rule evaluates
to `ask` on a headless run, the host answers by itself rather than consulting
anyone. Write the rule as `allow` if the tool should proceed unattended, or run
the task interactively.

Earlier versions of this page documented a `BURIN_TOOL_APPROVAL_URL` endpoint
with a request and response body. No Burin process has ever read that variable,
so setting it changed nothing. The removal is tracked in bc#6525; building a
real bridge is separate work.

## Common Rules

Allow safe read/search:

```json
{
  "version": 1,
  "rules": [
    {
      "id": "allow-safe-read",
      "action": "allow",
      "match": { "tool": ["read", "look", "search"], "side_effect": "read_only" },
      "reason": "Read-only project inspection is safe."
    }
  ]
}
```

Ask before editing source:

```json
{
  "id": "ask-source-edits",
  "action": "ask",
  "match": { "tool_kind": "edit", "path": "Sources/**" },
  "reason": "Source edits need a visible approval checkpoint."
}
```

Keep file tools away from `.env` and secret files:

```json
{
  "id": "deny-env",
  "action": "deny",
  "match": { "path": "**/.env*" },
  "reason": "Environment files may contain secrets."
}
```

This stops Burin's file tools, not a program that a shell command starts. See
[What a path rule covers](#what-a-path-rule-covers).

Deny network tools:

```json
{
  "id": "deny-network",
  "action": "deny",
  "match": { "side_effect": "network" },
  "reason": "Network access is disabled for this workspace."
}
```

Allow one MCP tool:

```json
{
  "id": "allow-github-issue-view",
  "action": "allow",
  "match": { "mcp_server": "github", "mcp_tool": "issue.view" },
  "reason": "Issue reads are approved for triage."
}
```

## Composition Binding Scopes

Composition runs are parent transcript rows with child binding operations.
Policy applies to each child operation:

- Read-only child bindings can be allowed by existing `side_effect:
  "read_only"`, read tool, path, or MCP read rules.
- Write, process, and network child bindings match the same
  `workspace_write`, `process_exec`, and `network` rules as ordinary tool calls.
- Approval memory is saved against the child binding scope, such as
  `tool=read_file,path=Sources/App.swift,side_effect=read_only` or
  `mcp_server=github,mcp_tool=issue.view`, not against an arbitrary future
  composition snippet.
- Denied or approval-gated children appear as `denied` or `approval-gated` in
  IDE, TUI, and headless session output.

Example read-only composition rule:

```json
{
  "id": "allow-read-only-composition",
  "action": "allow",
  "match": { "side_effect": "read_only", "path": "Sources/**" },
  "reason": "Read-only source inspection is approved."
}
```

## OpenCode Import

`/permissions import-opencode` and `burin import opencode` map OpenCode-style
`allow`, `ask`, and `deny` permission bags into Harn rules. They also understand
current tool-scoped objects such as:

```json
{
  "permission": {
    "bash": { "git status": "allow" },
    "edit": "ask"
  }
}
```

Use `--dry-run` first to preview the generated policy before writing it to the
workspace or user layer. The broader compatibility import flow is documented in
[`imports.md`](imports.md).

## Mutation Receipts

Every durable change to a policy layer appends one JSON line to the mutation
ledger, so an auditor can see what changed without diffing snapshots of the
policy file:

- User-layer changes: `~/.burin/receipts/mutations.ndjson`
- Workspace-layer changes: `<project>/.burin/receipts/mutations.ndjson`

The ledger sits beside the layer it records, so auditing a `.burin` root does
not require knowing which directory the operator ran from. Each line carries
the subsystem, the action (`rule.add`, `rule.remove`, `approval.remember`,
`approval.revoke`, `layer.import`), the rule id, the layer, the recording
timestamp, the invocation that made the change, and a before/after SHA-256 of
the policy file. A refused edit — to a `managed` or `locked` layer, or to a
workspace layer without workspace trust — is recorded too, with
`"outcome": "error"` and matching digests showing the file was left alone.

Reading policy is not mutating it: `permissions list`, `explain`, `validate`,
and `approvals list` write nothing.

Each line also carries a `mode`: `attested` when Burin bracketed the write
itself and the before/after digests are its own matched observations, or
`delegated` when Burin asked another program to write and is reporting what
that program named. An operation containing both kinds has mode `mixed`.
Schema `burin.mutation-receipt/4` carries an `artifacts` array, with each path's
own mode, before-state, after-state, and measured `changed` value. An unobserved
state leaves `changed` unset rather than claiming that nothing changed.
Permission writes are always `attested`. Read each artifact's mode before
treating its two digests as a pair.

The ledger's owner is `burin_tui_util::mutation_receipt`, which is shared
rather than permission-specific — the boundary it draws is "mutates durable
state", not "runs under the agent engine". Other subsystems that keep
their own ad-hoc ledgers (`.burin/worktree-lifecycle-runs.jsonl`, the harnpack
import receipts) have not been folded in yet.
