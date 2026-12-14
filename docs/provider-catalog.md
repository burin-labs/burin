# Provider Catalog

Burin consumes Harn's generated provider catalog rather than maintaining
separate Swift and TypeScript model lists.

## Files

- `Sources/BurinCore/Resources/providers.toml` is Burin's overlay. Use it for
  Burin-specific aliases, local model routes, private/internal providers, and
  temporary model entries that have not moved into Harn yet. See
  [Keeping the overlay a delta](#keeping-the-overlay-a-delta) before adding a
  `[models.<id>]` row.
- `Sources/BurinCore/Resources/provider-catalog/provider-catalog.json` is the
  single checked-in copy of catalog data. Swift, server, portal, site, and the
  Rust TUI read this JSON artifact instead of embedding package-local copies.
- `Sources/BurinCore/Resources/provider-catalog/harn-provider-catalog.d.ts`
  contains Harn-generated TypeScript declarations for packages that read the
  JSON artifact directly.
- `Sources/BurinCore/Providers/HarnProviderCatalog.generated.swift` is Harn's
  type-only Swift schema binding. Swift also reads the central JSON file.
- `npm/cli/provider-catalog/` is copied from the same generated directory when
  packaging the Rust CLI so installed TUI/headless runs can render and resolve
  the catalog offline.
- `burin-portal/src/server/providerCatalog.ts` and `site`'s `virtual:provider-catalog` Vite module are small readers for the
  central JSON artifact.

## Updating

After changing provider metadata, run:

```bash
pnpm run codegen:models
```

The generator shells out to:

```bash
./scripts/harnw provider catalog export \
  --overlay Sources/BurinCore/Resources/providers.toml \
  --output-dir Sources/BurinCore/Resources/provider-catalog
```

Then it copies the generated Swift schema binding into the checked-in consumer
path. TypeScript consumers keep importing the shared `.d.ts` declaration file
and loading `provider-catalog.json` directly.

The generator also projects `models.*.capabilities` from Burin's overlay into
the generated artifact. Harn's public capability matrix remains the upstream
source of truth, but the overlay needs to describe private/local routes before
they can be promoted into Harn.

## Keeping the overlay a delta

`[models.<id>]` replaces a whole row. On an id Harn already ships that is
almost never what you want: the copy drops every baseline field it does not
restate — `strengths`, `tier`, `open_weight`, a deprecation marker, sometimes
`wire_model` — and it freezes pricing and context windows, because the local
copy is what wins the merge. Nothing warns; upstream refreshes simply stop
arriving for that route.

Reach for the narrowest tool that fits:

| You want to | Use |
| --- | --- |
| add a route Harn does not carry | `[models.<id>]` |
| change one thing about a route Harn carries | `[patch.models.<id>]` |
| hide a baseline route from Burin | `[suppress]` |

`pnpm run lint:harn` runs the `provider-overlay-audit` job, which calls
`harn provider catalog overlay-audit --check` through the pinned runtime. It
fails on any entry the baseline already covers and prints the `[patch.models]`
that replaces a whole-row copy. The job reports a skip while `.harn-version`
predates the subcommand.

Two things the audit cannot decide for you:

- A finding that says `restores ...` changes the shipped catalog by handing
  those fields back to Harn. Read the regenerated artifact diff. If Burin means
  to keep its own value, pin that one field in the patch — the surviving `tier`
  pins on the local Qwen3.6 GGUFs are the example: Burin rates them
  frontier-capable for local work where Harn's row says mid.

  Pin a field because Burin genuinely disagrees about the route, never to steer
  a Burin decision that reads the field. Plan access used to be priced off
  `tier`, which meant fifteen rows carried `tier = "mid"` pins that were really
  billing policy wearing a capability field. The plan gate is gone and those
  pins went with it.
- Removing an overlay entry is only safe against the baseline Burin actually
  pins. Run the audit through `scripts/harnw`, never a locally built harn: the
  Harn checkout is always ahead of the release we pin, so it will call entries
  redundant that the shipped baseline still needs. Deleting the `opus` alias on
  that advice silently retargets it at the previous Opus generation.

The regenerated artifact diff is what actually proves a change is safe. After
`pnpm run codegen:models`, check that no model or alias disappeared, no alias
was retargeted, and every changed field got *richer* rather than emptier. Both
of the mistakes above were caught there and nowhere else.

## Drift Check

Run this before opening a PR:

```bash
pnpm run codegen:models:check
```

`pnpm run lint:harn` also runs the drift check. If it fails, regenerate with
`pnpm run codegen:models` and commit all generated artifact updates.

## Refresh Cadence

Harn owns upstream catalog refresh. In a Harn source checkout, its refresh
commands use the checked-in workflow and fixtures:

```bash
harn provider catalog refresh --check
harn provider catalog refresh --live
```

`--check` compares fixture output with committed goldens; it doesn't check live
provider state. `--live` reads provider sources. Both use
[`scripts/update_provider_catalog.harn`](https://github.com/burin-labs/harn/blob/main/scripts/update_provider_catalog.harn)
and write reports under `.harn-runs/provider_catalog/` in the Harn checkout.
The [current parser](https://github.com/burin-labs/harn/blob/main/crates/harn-cli/src/cli/providers.rs)
owns the flags. Durable public changes land in Harn before Burin adopts them.

## Offline Batch Workloads

For eval, judge, and LoRA corpus work that can tolerate provider-side async
turnaround, use Harn model-batch receipts instead of adding provider-specific
batch code in Burin. The batch procedure and its receipt contract belong to the
evaluation tooling, which keeps them beside the eval runner.
