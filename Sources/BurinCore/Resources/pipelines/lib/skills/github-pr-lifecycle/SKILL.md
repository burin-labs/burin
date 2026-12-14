---
name: github-pr-lifecycle
short: "Drive GitHub PRs non-interactively: find or open the PR, keep its branch current, publish a clear body, and enable safe auto-merge."
description: Use this skill when creating, updating, reviewing, or merging a GitHub pull request from a local branch or hosted agent workflow.
when-to-use: The repo has GitHub metadata, a PR template, GitHub Actions, CODEOWNERS, or the task mentions `gh`, pull requests, merge queues, auto-merge, or PR publication.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["git", "run", "read", "edit", "write", "verify", "glob", "search"]
paths: [".github/**", "CODEOWNERS", "CONTRIBUTING.md"]
---

# GitHub PR Lifecycle

Use existing product surfaces first. Burin's structured `git` tool handles
local branch, commit, push, and open-PR operations. Harn GitHub connector
helpers handle hosted workflows. `gh` is the local CLI fallback.

## Orient

- Check for an existing PR before creating one:
  `gh pr view --json number,title,state,url,headRefName,baseRefName,isDraft`
  or `gh pr list --head <branch> --json number,url,state`.
- Read the repo PR template and contribution instructions before drafting the
  body.
- Compare against the intended base branch, not only the working tree:
  `git diff <base>...HEAD`.
- Prefer draft PRs while verification is still running or the scope is still
  changing.

## Open or Update

- Make PR creation non-interactive. Supply title, body, base, and draft state
  explicitly.
- PR bodies should tell the end-to-end behavior story, user-visible impact,
  verification performed, and honest blind spots. Do not list every changed
  file; the diff already does that.
- If closing an issue is intentional, use GitHub's linking keywords in the
  body. Do not add them casually.
- For fork or cross-repo PRs, verify the head repo/branch and maintainer-edit
  permissions before promising that you can push fixes.

## Keep current

- Prefer the repo's policy for updating PR branches: merge queue/update-branch,
  rebase, or merge-from-base.
- When rewriting a PR branch, use `--force-with-lease` and verify the remote
  head did not move unexpectedly.
- Resolve conflicts locally when they involve generated files, lockfiles,
  renames, or code owners; GitHub's web editor is only suitable for simple
  line conflicts.

## Merge

- Do not merge on green-looking local tests alone. Check required PR checks,
  reviews, mergeability, and branch protection.
- If the repo uses a merge queue, let the queue own the final merge command.
- For auto-merge, prefer connector/helper APIs when available; locally,
  `gh pr merge --auto` is the fallback. Add `--squash`, `--merge`, or
  `--rebase` only when repo policy requires that strategy.
- Use `--match-head-commit <sha>` for high-risk merges so a late push cannot
  change what gets merged.

## Footguns

- `gh pr create --dry-run` may still push git changes; do not treat it as a
  side-effect-free command.
- `gh pr view` without an argument depends on branch association and can miss
  fork PRs. Fall back to explicit PR number, URL, or `--head`.
- A PR can be green for the head branch while a merge queue or merge commit
  fails. Check the queue or merge-group status before declaring it landable.
