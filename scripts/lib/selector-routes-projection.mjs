import fs from "node:fs"
import path from "node:path"

// Rust's selector resolver authors this versioned projection. JavaScript
// consumers share one reader so an unsupported contract cannot look like a
// current route table on one path and an absent table on another.
export const SELECTOR_ROUTES_SCHEMA = "burin.selector_routes.v1"

// The fields `SelectorRoute` (crates/burin-tui/util/src/model_catalog_selector_routes.rs)
// declares non-optional. Serde refuses a row missing any of them, so this reader
// refuses it too: a row that arrives here half-built is a stale or hand-edited
// artifact, and both JavaScript consumers read a route's absent `provider` as
// "this selector names no provider" — a silent pass, not a refusal.
const REQUIRED_ROUTE_FIELDS = ["selector", "provider", "modelId", "status"]

export function selectorRoutesPath(repoRoot) {
  return path.join(repoRoot, "Sources", "BurinCore", "Resources", "selector-routes.generated.json")
}

export function readSelectorRoutesProjection(repoRoot) {
  const at = selectorRoutesPath(repoRoot)
  const projection = JSON.parse(fs.readFileSync(at, "utf8"))
  if (projection?.schema !== SELECTOR_ROUTES_SCHEMA) {
    throw new Error(
      `unsupported selector routes schema ${String(projection?.schema ?? "<missing>")}; ` +
        `expected ${SELECTOR_ROUTES_SCHEMA}`,
    )
  }
  if (!Array.isArray(projection.routes)) {
    throw new Error("selector routes projection has no `routes` array")
  }
  projection.routes.forEach((route, index) => {
    const at = `routes[${index}]`
    if (route === null || typeof route !== "object" || Array.isArray(route)) {
      throw new Error(`selector routes projection ${at} is not a route record`)
    }
    for (const field of REQUIRED_ROUTE_FIELDS) {
      if (typeof route[field] !== "string") {
        throw new Error(
          `selector routes projection ${at} is missing required string \`${field}\`` +
            `${route.selector === undefined ? "" : ` (selector ${JSON.stringify(route.selector)})`}`,
        )
      }
    }
    if (route.selector === "") {
      throw new Error(`selector routes projection ${at} has an empty selector`)
    }
    if (route.supersededBy !== undefined && typeof route.supersededBy !== "string") {
      throw new Error(`selector routes projection ${at} has a non-string \`supersededBy\``)
    }
  })
  return { at, routes: projection.routes }
}
