// Fail when Burin's providers.toml overlay carries entries the pinned Harn
// catalog already covers.
//
// An overlay entry that restates the baseline is a second copy of a fact Harn
// owns: the next upstream pricing or context-window refresh stops at the
// overlay, silently, because the stale local copy wins the merge. A whole-row
// `[models.<id>]` copy is worse — it also drops every baseline field it forgot
// to restate. `harn provider catalog overlay-audit` names both and prints the
// `[patch.models]` that replaces them.
//
// The audit only means anything against the baseline Burin actually ships, so
// this runs through `scripts/harnw` (the pinned runtime), not a locally built
// harn.

import { spawnSync } from "node:child_process"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

import { resolveProviderCatalogOverlayAuditCommand } from "./lib/harn-provider-catalog-command.ts"

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const harn = resolve(repoRoot, "scripts/harnw")
const overlay = resolve(repoRoot, "Sources/BurinCore/Resources/providers.toml")

function main(): number {
  const command = resolveProviderCatalogOverlayAuditCommand(harn, repoRoot)
  if (!command) {
    console.log(
      "provider-overlay-audit: skipped — the pinned harn has no `provider catalog overlay-audit`.\n" +
        "This gate starts running at the next `.harn-version` bump.",
    )
    return 0
  }

  const result = spawnSync(harn, [...command, "--overlay", overlay, "--check"], {
    cwd: repoRoot,
    encoding: "utf8",
    stdio: ["ignore", "inherit", "inherit"],
  })
  if (result.error) {
    console.error(`provider-overlay-audit: failed to run harn: ${result.error.message}`)
    return 1
  }
  if (result.status !== 0) {
    console.error(
      "\nFix each entry above, then re-run `pnpm run codegen:models`.\n" +
        "Entries reported as `restores ...` change the shipped catalog by handing\n" +
        "those fields back to Harn — read the regenerated artifact diff before\n" +
        "committing, and pin a field in the patch if Burin means to keep it.",
    )
  }
  return result.status ?? 1
}

process.exit(main())
