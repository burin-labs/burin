---
name: git-worktrees
short: Use isolated worktrees and branches without touching another session's checkout, branch, cache, or uncommitted edits.
description: Use this skill when working in a Git worktree, creating isolated branches, coordinating multiple agents or sessions, cleaning up sibling checkouts, or avoiding cross-branch interference.
when-to-use: The repository is a Git worktree, the task asks for isolated branches, or concurrent agents may be working in the same repo family.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["git", "run", "read", "verify", "glob", "search"]
paths: [".git"]
---

# Git worktrees

Assume another session may be editing a sibling checkout. Keep state isolated.

## Rules

- Inspect first:

  ```sh
  git worktree list --porcelain
  git status --short --branch
  ```

- Create a unique branch in a sibling directory:

  ```sh
  git fetch origin
  git worktree add -b agent/my-task ../repo-my-task origin/main
  ```

- Use `git -C <path>` when operating outside the current worktree.
- A linked worktree usually has a `.git` file whose first line starts with
  `gitdir:`. Do not assume `.git` is a directory.
- Do not reuse a branch that is already checked out in another worktree.
- Put heavy build caches under the current worktree when possible:
  `CARGO_TARGET_DIR="$PWD/.target"`, package-manager stores under `.cache/`, or
  the repo's existing per-worktree setup script.
- Before removing a worktree, verify it is clean and not in use:

  ```sh
  git -C ../repo-my-task status --short
  git worktree remove ../repo-my-task
  ```

## Verification

- Run `git status --short --branch` in the worktree that owns the edits.
- Confirm `git diff --stat` only includes the intended files.
- Run the narrow checks from that worktree, not from the main checkout.
