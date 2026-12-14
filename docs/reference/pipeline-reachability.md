# Pipeline reachability

The `pipeline-reachability` policy in `scripts/lint-harn.ts` rejects every
production `.harn` module with no executable caller. It uses the pinned Harn
runtime's resolved import graph and checks the graph against a filesystem census.
It reports module, entry, reachable, and pending counts plus each failing path.
There is no allowlist.

Roots are executable `pipeline` and `main` declarations in the pipeline tree
and repository scripts, plus the package's `lib.harn` export surface used by
manifest hooks. Script tests and fixtures are never roots. Tests can exercise
reachable production modules, but importing a production module only from a test
does not establish a product path. Comments and fixture strings cannot declare
an entry.

The November 1, 2026 audit retained these modules that the pipeline-only census
had reported as unreachable. Paths in the first column are relative to
`Sources/BurinCore/Resources/pipelines`.

| Module | Executable caller |
| --- | --- |
| `infra/repo-hud-path-facts.harn` | Its standalone `main` entry; no native UI caller was found |
| `lib/hooks/host-delegates.harn` | Root `lib.harn` exports the delegates named by `harn.toml` hooks |
| `lib/runtime/issue-ask-headings.harn` | `scripts/generate-issue-ask-headings.harn` |
| `lib/tool-contracts/catalog.harn` | `scripts/generate-agent-tool-catalog.harn` |
| `lib/tool-contracts/profile.harn` | The catalog generator and `scripts/export-agent-tool-catalog.harn` |

The remaining twenty-three modules and their dedicated tests were deleted. Mixed
regressions import the surviving owning modules directly. The workflow design
document points to the live session-goal pin rather than the deleted task-plan
card.

The gate proves static module reachability, not function coverage or frequency
of execution. A reachable module may still load unnecessarily for a particular
mode. Use a runtime flight recording to establish that separate claim.
