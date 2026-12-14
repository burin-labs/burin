---
name: review-feedback
short: "Address PR review feedback by fetching unresolved threads, fixing actionable issues, verifying, and responding with evidence."
description: Use this skill when a task mentions review comments, requested changes, unresolved threads, suggested changes, reviewer feedback, or re-requesting review.
when-to-use: The repo has PR review metadata or the user asks to address review comments, requested changes, or reviewer feedback.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: [".github/**", "CODEOWNERS", "CONTRIBUTING.md"]
---

# Review Feedback

Review feedback is a queue of claims to verify, not a list of edits to apply
blindly.

## Gather

- Fetch current PR metadata, review decisions, and unresolved threads. Prefer
  the GitHub app/connector or GraphQL when thread resolution state matters;
  use `gh pr view`, `gh pr diff`, and `gh api graphql` as local fallbacks.
- Read the current file around each comment. Comments can be stale after
  rebases or prior fixes.
- Classify each item as actionable, already fixed, duplicate, out of scope,
  needs clarification, or intentionally rejected.

## Implement

- Fix actionable issues in the smallest coherent patch.
- Preserve the reviewer's intent, but do not apply a suggested change that
  breaks surrounding code, tests, security, or repo conventions.
- When feedback reveals a general bug, fix the underlying behavior and add or
  update focused verification.
- Keep commits scoped. Avoid mixing review-response fixes with unrelated
  cleanup.

## Respond

- For each resolved thread, leave a short response that names the fix and the
  verification when useful.
- For out-of-scope feedback, propose a follow-up issue or explain the boundary.
- Do not mark a thread resolved unless the code is fixed, the reviewer agreed,
  or you have given a clear rationale for not changing it.
- Re-request review only after all material feedback is handled and checks are
  fresh for the current head SHA.
