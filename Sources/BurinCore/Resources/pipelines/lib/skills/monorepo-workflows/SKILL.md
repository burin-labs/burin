---
name: monorepo-workflows
short: Map package boundaries first; run filtered/affected commands instead of rebuilding the whole workspace by default.
description: Use this skill when a repo uses pnpm/yarn/npm workspaces, Turborepo, Nx, Lerna, Rush, Bazel, or multiple apps/packages that share code. Use it for cross-package impact analysis, scoped test/build commands, versioning, generated files, and monorepo CI fixes.
when-to-use: The project contains workspace manifests, apps/packages directories, turbo/nx/lerna/rush config, or the task touches shared packages and package-local ownership boundaries.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["pnpm-workspace.yaml", "turbo.json", "nx.json", "lerna.json", "rush.json", "package.json", "packages/**", "apps/**"]
---

# monorepo workflows

Monorepo work is mostly boundary work. First identify the package graph, then
scope edits and verification to the packages that can actually be affected.

## Rules

- Read the workspace map before editing: workspace manifest, root package
  scripts, package-local README/AGENTS files, and dependency edges.
- Prefer package-local commands or affected/filter commands:
  - pnpm: `pnpm --filter <pkg> test`
  - Turborepo: `turbo run test --filter=<pkg>`
  - Nx: `nx affected -t test`
  - Bazel: target-specific `bazel test //path:target`
- When editing a shared package, identify direct consumers and run at least one
  consumer check if the change crosses a public API boundary.
- Do not hand-edit generated package graph, lockfile, or version metadata unless
  the repo's documented release tool expects that.
- For package publishing, prefer the repo's changeset/release workflow over
  manual version edits.
- Keep root-wide commands for final or high-risk verification. During iteration,
  use the smallest command that exercises the changed boundary.

## Verification

- Record the package(s) changed, affected consumers, and exact scoped commands.
- If a root command is too expensive, state which scoped command was run and what
  risk remains.
- For CI failures, reproduce the same filtered command and environment variable
  shape when possible.
