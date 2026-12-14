---
name: git
short: "Use Git cautiously: inspect status first, preserve unrelated work, and keep commits/branches scoped to the task."
description: Use this skill when working in a Git checkout, preparing commits, rebasing, pushing branches, or inspecting diffs while preserving concurrent work.
when-to-use: The project is inside a Git checkout or the task mentions branches, commits, diffs, or pull requests.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Git

Treat the worktree as shared unless proven otherwise.

## Baseline

- Inspect `git status --short --branch` before editing, staging,
  committing, rebasing, or switching branches.
- Read the relevant diff before deciding what to stage:
  `git diff`, `git diff --staged`, and `git log --oneline <base>..HEAD`.
- Preserve unrelated user or agent changes. Do not clean, reset, checkout,
  stash, or restore files you did not intentionally modify unless the user
  explicitly asks for that operation.
- Determine the base branch from repo context (`origin/HEAD`, PR metadata,
  or project instructions). Do not assume `main`, `master`, or `develop`.
- If your tool list offers a structured Git tool, prefer it for the operations
  it covers (`status`, `diff`, `add`, `commit`, `push`, `open_pr`). Going
  through that tool keeps approval and command-safety policy attached.
  Otherwise — and for any operation it does not cover — run Git through the
  command tool.

## Branches and Commits

- Keep branches and commits scoped to one coherent behavior change.
- Stage explicit paths rather than broad `git add .` unless the status has
  been audited and every path belongs to the change.
- Commit generated files only when the repo's release or drift-check rules
  require them.
- Write commit messages about behavior and verification, not the agent or
  the session.
- Run `git diff --check` before finalizing a patch to catch whitespace and
  conflict-marker mistakes.

## Updating published branches

- Fetch before rebasing or merging a base branch.
- Prefer `git rebase <base>` for a private feature branch when the repo uses
  linear history; prefer merge/update commands when repo policy says so.
- Use `git push --force-with-lease`, not plain `--force`, after rewriting a
  published branch. Be aware that background fetches can weaken the implicit
  lease; for high-risk branches, use an explicit expected ref or a dedicated
  push remote.
- Never force-push shared release, default, or protected branches unless the
  user explicitly authorizes the exact ref and reason.

## Merge and Conflict Hygiene

- When resolving conflicts, inspect both sides and the surrounding file.
  Do not mechanically accept one side for source files.
- For generated files, lockfiles, and formatted outputs, prefer the repo's
  generator or formatter after choosing the semantic source of truth.
- After a rebase or conflict repair, rerun the narrow check that exercises
  the touched behavior before pushing.

## Footguns

- `git pull` may merge or rebase depending on user config. Prefer explicit
  `git fetch` plus `git rebase` or `git merge`.
- `gh pr checkout` can check out fork PRs, but pushing fixes may require a
  different remote or maintainer-edit permission.
- Submodules, sparse checkouts, LFS files, and CRLF normalization can make a
  small-looking diff risky. Inspect status and attributes before changing
  those files.
