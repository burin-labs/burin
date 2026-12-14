---
name: pr-green
short: "Get PRs to green by reading failing check logs, reproducing narrowly, fixing root causes, and auditing reruns instead of guessing."
description: Use this skill when a pull request, merge queue entry, or CI run is failing, pending, flaky, or needs to be driven to green.
when-to-use: The repo has CI configuration or the task mentions failing checks, GitHub Actions, logs, merge queues, flaky tests, or getting a PR green.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: [".github/workflows/**", ".buildkite/**", ".circleci/**", ".gitlab-ci.yml", "azure-pipelines.yml"]
---

# PR Green

CI repair is an evidence loop. Read the actual failed check, reproduce the
smallest useful slice, fix the cause, and re-check the PR.

## Triage

- Start with structured status: `gh pr checks --json name,bucket,state,link`
  or the Harn GitHub connector's PR/check helpers.
- If checks are pending, watch compactly instead of polling by hand:
  `gh pr checks --watch --fail-fast` or `gh run watch --compact --exit-status`.
- Fetch failing logs, not screenshots or summaries. For GitHub Actions use
  `gh run view <run-id> --log-failed`; for a specific job, use
  `gh run view --job <job-id> --log-failed`.
- Identify the first real failure. Later failures are often cascades.

## Fix

- Reproduce locally with the narrowest command that covers the failure.
- Read the test and code before changing either. Do not blindly rerun, skip,
  xfail, or relax assertions to make CI pass.
- If the failure is generated-artifact drift, run the generator and commit the
  generated output only when the repo expects it.
- If the failure is environment-specific, encode the real environment contract
  in code, docs, or CI config; do not bake in one developer machine.
- If the failure is unrelated infrastructure or a known flaky test, rerun only
  the failed job and say why. Do not call a rerun a fix.

## Audit before merge

- Re-check required checks after every push. CI attached to an old head SHA is
  stale evidence.
- Inspect uploaded artifacts, JSONL transcripts, logs, and test output when
  they are part of the behavior being changed.
- Confirm the PR body's verification section matches what actually ran.
- If auto-merge is enabled, verify it targets the current head SHA.

## CI security footguns

- Do not checkout or run untrusted fork code in privileged
  `pull_request_target` or `workflow_run` jobs.
- Use least-privilege `permissions:` for `GITHUB_TOKEN`.
- Treat PR titles, branch names, labels, issue bodies, and commit messages as
  untrusted input in workflow shell scripts. Pass them through environment
  variables and quote them.
- Do not cache directories containing tokens, `.env` files, credentials, or
  generated auth config. Fork PRs may be able to read base-branch caches.
- Prefer pinned third-party actions by full commit SHA for privileged jobs.
