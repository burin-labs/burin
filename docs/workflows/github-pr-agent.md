# Self-Hosted GitHub PR Agent

`burin headless agent --from-pr` is the local entrypoint for PR/comment-triggered
background runs. This page shows the self-hosted GitHub Actions path for teams
that run their own runner and credentials.

Example workflow:

```yaml
name: Burin PR Agent

on:
  issue_comment:
    types: [created]

permissions:
  contents: write
  pull-requests: write
  issues: write

jobs:
  burin:
    if: >
      github.event.issue.pull_request &&
      contains(github.event.comment.body, '@burin')
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          ref: refs/pull/${{ github.event.issue.number }}/head
          fetch-depth: 0
      - uses: ./.github/actions/burin-pr-agent
        with:
          burin: burin
          task: "Repair the PR, verify it, push a branch, and summarize the result."
          goal: "Restore green CI without weakening the changed behavior"
          goal-acceptance: "The scoped project verifier passes after a reviewable edit"
          verify-command: "pnpm test"  # your project's own check command
          spend-limit-usd: "1.00"
          checkpoint: "true"
          require-tool-call-events: "true"
          trust-workspace: "true"
```

The wrapper derives the PR URL and trigger comment from `GITHUB_EVENT_PATH`,
runs `burin headless agent --from-pr`, commits real file changes to a
`burin-agent/pr-<number>-<run>` branch when enabled, and posts a concise PR
comment through `gh pr comment`.

The named run-contract inputs above are projected into the existing headless
surface rather than interpreted by the action. Harn persists the prepared-run
authority events, including the hard budget, while Burin persists the session
record and terminal outcome. The wrapper refuses to push when the returned
terminal receipt is missing, incomplete, or disagrees with its append-only
event log. `checkpoint: true` adds the existing hidden Git snapshot so the
whole run can be reverted.

`trust-workspace: true` is a separate, explicit acknowledgement that the
non-interactive run may execute code from the checked-out PR. Keep it false for
untrusted triggers. The dispatch-only Harn-repin workflow enables it only after
its protected environment gate and GitHub App authorization have succeeded.

Use `llm-mock: path/to/replay.jsonl` for a deterministic no-provider rehearsal.
The same goal, verifier, budget, checkpoint, receipt, and terminal-verdict path
runs; only provider I/O is replaced by the replay fixture.

For branches that must satisfy required-signature protection, set
`signed-push: true` on the composite action or export
`BURIN_PR_AGENT_SIGNED_PUSH=1` for the script. The released connector publishes
the selected working tree to `GITHUB_REPOSITORY` or `BURIN_PR_AGENT_REPOSITORY`.
It preserves the local branch and index, checks the remote head, and verifies
GitHub's signature before reporting publication.

Set `GH_TOKEN` to your GitHub App token when the repair should start CI.
The publisher preserves `GH_TOKEN`, then `GITHUB_TOKEN`, then
`GITHUB_INSTALLATION_TOKEN`, or uses the runner's existing `gh` login.
The signed composite action falls back to its workflow token when none exists.
PR workflows started by a workflow token require approval before running;
use an App token for unattended CI. See [GitHub's token rules](https://docs.github.com/en/actions/concepts/security/github_token#when-github_token-triggers-workflow-runs).
Publication grants the token to Harn's HTTP client; Git subprocesses receive
no token environment variable.
