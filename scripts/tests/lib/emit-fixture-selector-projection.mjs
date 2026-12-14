#!/usr/bin/env node
// Materialize selector-routes.generated.json for a fixture that ships its own
// synthetic provider catalog.
//
// WHY THIS EXISTS. provider-key-preflight.mjs must read the generated selector
// projection and compare it against its own resolution, because a preflight that
// skips the comparison exits 0 exactly like one that agreed. It refuses a
// projection it cannot read, and it refuses a readable projection that omits a
// selector the catalog DECLARES — an omitted row there means the artifact is
// stale, not that the selector is undeclared. A fixture with a synthetic catalog
// therefore cannot hand it an empty routes list: every selector the fixture
// resolves is one its own catalog declares.
//
// WHAT THIS IS NOT. This is fixture data, not the selector grammar. The real
// artifact is authored by the Rust resolver in
// crates/burin-tui/util/src/model_catalog_selector_routes.rs, which is its one
// owner; the preflight's agreement with THAT artifact is proved in
// scripts/tests/test-provider-key-preflight.mjs against the real file. What is
// mirrored here is the generator's structural ENUMERATION of declared selectors,
// over catalogs that are deliberately trivial: aliases pointing straight at
// model ids, no retirements, no ambiguity.
//
// Usage: emit-fixture-selector-projection.mjs --repo-root <fixture root>

import fs from "node:fs"
import path from "node:path"

const args = process.argv.slice(2)
const rootIndex = args.indexOf("--repo-root")
if (rootIndex < 0 || !args[rootIndex + 1]) {
  console.error("emit-fixture-selector-projection: --repo-root <path> is required")
  process.exit(2)
}
const repoRoot = path.resolve(args[rootIndex + 1])
const catalogPath = path.join(
  repoRoot,
  "Sources",
  "BurinCore",
  "Resources",
  "provider-catalog",
  "provider-catalog.json",
)
const outPath = path.join(repoRoot, "Sources", "BurinCore", "Resources", "selector-routes.generated.json")

const catalog = JSON.parse(fs.readFileSync(catalogPath, "utf8"))
const routes = new Map()
const add = (selector, provider, modelId) => {
  const key = String(selector ?? "").trim()
  if (key === "" || routes.has(key)) {
    return
  }
  routes.set(key, { selector: key, provider: String(provider), modelId: String(modelId), status: "ok" })
}

for (const model of catalog.models ?? []) {
  add(model.id, model.provider, model.id)
  add(`${model.provider}/${model.id}`, model.provider, model.id)
  for (const alias of model.aliases ?? []) {
    add(alias, model.provider, model.id)
    add(`${model.provider}/${alias}`, model.provider, model.id)
  }
}
for (const alias of catalog.aliases ?? []) {
  add(alias.name, alias.provider, alias.model_id)
  add(alias.model_id, alias.provider, alias.model_id)
  add(`${alias.provider}/${alias.name}`, alias.provider, alias.model_id)
}
for (const variant of catalog.variants ?? []) {
  // A variant names its own route in the catalog. Refuse rather than guess if a
  // fixture ever ships one that does not: a silently skipped row is the absence
  // this whole file exists to stop being invisible.
  if (!variant.provider || !variant.model_id) {
    console.error(
      `emit-fixture-selector-projection: variant ${variant.id ?? "<unnamed>"} in ${catalogPath} names no provider/model_id; teach this emitter how to resolve it.`,
    )
    process.exit(2)
  }
  add(variant.id, variant.provider, variant.model_id)
}

const ordered = [...routes.values()].sort((a, b) => (a.selector < b.selector ? -1 : a.selector > b.selector ? 1 : 0))
fs.mkdirSync(path.dirname(outPath), { recursive: true })
fs.writeFileSync(outPath, `${JSON.stringify({ schema: "burin.selector_routes.v1", routes: ordered }, null, 2)}\n`)
