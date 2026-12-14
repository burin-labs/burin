#!/usr/bin/env node
import fs from "node:fs"
import path from "node:path"
import {
  readSelectorRoutesProjection,
  selectorRoutesPath,
} from "./lib/selector-routes-projection.mjs"

function parseArgs(argv) {
  const out = {}
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]
    if (!arg.startsWith("--")) {
      continue
    }
    const eq = arg.indexOf("=")
    if (eq >= 0) {
      out[arg.slice(2, eq)] = arg.slice(eq + 1)
      continue
    }
    out[arg.slice(2)] = argv[index + 1] ?? ""
    index += 1
  }
  return out
}

function normalizePath(repoRoot, candidate) {
  const raw = String(candidate ?? "").trim()
  if (raw === "") {
    return null
  }
  return path.resolve(path.isAbsolute(raw) ? raw : path.join(repoRoot, raw))
}

function dotenvCandidatePaths(repoRoot) {
  const raw = [process.env.BURIN_EVAL_ENV_FILE || process.env.BURIN_EVAL_DOTENV_PATH, path.join(repoRoot, ".env")]
  if (process.env.HOME) {
    raw.push(path.join(process.env.HOME, "projects", path.basename(repoRoot), ".env"))
    raw.push(path.join(process.env.HOME, "projects", "burin-code", ".env"))
  }

  const seen = new Set()
  const out = []
  for (const candidate of raw) {
    const resolved = normalizePath(repoRoot, candidate)
    if (resolved && !seen.has(resolved)) {
      seen.add(resolved)
      out.push(resolved)
    }
  }
  return out
}

function parseDotenvFile(file) {
  let text = ""
  try {
    text = fs.readFileSync(file, "utf8")
  } catch {
    return {}
  }

  const out = {}
  for (const rawLine of text.split(/\n/)) {
    const line = rawLine.replace(/\r$/, "").trim()
    if (line === "" || line.startsWith("#")) {
      continue
    }
    const normalized = line.startsWith("export ") ? line.slice("export ".length) : line
    const match = normalized.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/)
    if (match) {
      out[match[1]] = match[2]
    }
  }
  return out
}

function dotenvValues(repoRoot) {
  const values = {}
  const sources = {}
  for (const file of dotenvCandidatePaths(repoRoot)) {
    if (!fs.existsSync(file)) {
      continue
    }
    const parsed = parseDotenvFile(file)
    for (const [key, value] of Object.entries(parsed)) {
      if (process.env[key] == null && values[key] == null) {
        values[key] = value
        sources[key] = file
      }
    }
  }
  return { values, sources }
}

function catalogPath(repoRoot) {
  return path.join(
    repoRoot,
    "Sources",
    "BurinCore",
    "Resources",
    "provider-catalog",
    "provider-catalog.json",
  )
}

function readCatalog(repoRoot) {
  return JSON.parse(fs.readFileSync(catalogPath(repoRoot), "utf8"))
}

function sameCatalogId(lhs, rhs) {
  const left = String(lhs ?? "").trim()
  const right = String(rhs ?? "").trim()
  // Catalog ids are protocol atoms. The Rust resolver that owns selector
  // grammar compares them exactly; normalizing here can approve a selector the
  // runtime rejects before the generated projection has a row to compare.
  return left !== "" && right !== "" && left === right
}

function providerById(catalog, providerId) {
  return (catalog.providers ?? []).find((provider) => sameCatalogId(provider.id, providerId)) ?? null
}

function modelByProviderAndId(catalog, providerId, modelId) {
  return (
    (catalog.models ?? []).find(
      (model) => sameCatalogId(model.provider, providerId) && sameCatalogId(model.id, modelId),
    ) ?? null
  )
}

function modelByProviderAlias(catalog, providerId, modelRef) {
  const providerKey = String(providerId ?? "").trim()
  const modelKey = String(modelRef ?? "").trim()
  if (providerKey === "" || modelKey === "") {
    return null
  }
  for (const alias of catalog.aliases ?? []) {
    if (
      sameCatalogId(alias.provider, providerKey) &&
      (sameCatalogId(alias.name, modelKey) || sameCatalogId(alias.model_id, modelKey))
    ) {
      return modelByProviderAndId(catalog, alias.provider, alias.model_id)
    }
  }
  for (const model of catalog.models ?? []) {
    if (!sameCatalogId(model.provider, providerKey)) {
      continue
    }
    if (sameCatalogId(model.id, modelKey) || (model.aliases ?? []).includes(modelKey)) {
      return model
    }
  }
  return null
}

function resolveCatalogModel(catalog, requested) {
  const trimmed = String(requested ?? "").trim()
  if (trimmed === "") {
    return null
  }
  const separator = trimmed.indexOf(":")
  if (separator > 0) {
    const provider = trimmed.slice(0, separator)
    const modelId = trimmed.slice(separator + 1)
    if (modelId !== "" && providerById(catalog, provider)) {
      return { provider, modelId }
    }
  }
  // Declared aliases are exact selectors, including aliases whose names contain
  // a slash. They must win over the provider/model passthrough interpretation.
  const exactAlias = (catalog.aliases ?? []).find((alias) => alias.name === trimmed)
  if (exactAlias) {
    return { provider: exactAlias.provider, modelId: exactAlias.model_id }
  }
  const slashSeparator = trimmed.indexOf("/")
  if (slashSeparator > 0) {
    const provider = trimmed.slice(0, slashSeparator)
    const modelRef = trimmed.slice(slashSeparator + 1)
    if (modelRef !== "" && providerById(catalog, provider)) {
      const exactModel = (catalog.models ?? []).find((model) => model.id === trimmed)
      if (exactModel) {
        return { provider: exactModel.provider, modelId: exactModel.id }
      }
      const scoped = modelByProviderAlias(catalog, provider, modelRef)
      return scoped ? { provider: scoped.provider, modelId: scoped.id } : { provider, modelId: modelRef }
    }
  }
  for (const alias of catalog.aliases ?? []) {
    if (alias.model_id === trimmed) {
      return { provider: alias.provider, modelId: alias.model_id }
    }
  }
  for (const model of catalog.models ?? []) {
    if (model.id === trimmed || (model.aliases ?? []).includes(trimmed)) {
      return { provider: model.provider, modelId: model.id }
    }
  }
  return null
}

function suggestCatalogRoutes(catalog, requested) {
  const tokens = []
  for (const match of String(requested ?? "").toLowerCase().matchAll(/[a-z0-9]+/g)) {
    const token = match[0]
    if (token.length >= 4 && !tokens.includes(token)) {
      tokens.push(token)
    }
  }
  if (tokens.length === 0) {
    return []
  }

  const out = []
  const pushMatch = (label, haystack) => {
    if (label === "" || out.includes(label)) {
      return
    }
    const lower = haystack.toLowerCase()
    if (tokens.some((token) => lower.includes(token))) {
      out.push(label)
    }
  }
  for (const alias of catalog.aliases ?? []) {
    pushMatch(String(alias.name ?? ""), `${alias.name ?? ""} ${alias.model_id ?? ""}`)
  }
  for (const model of catalog.models ?? []) {
    const provider = String(model.provider ?? "")
    const modelId = String(model.id ?? "")
    if (provider !== "" && modelId !== "") {
      pushMatch(`${provider}:${modelId}`, `${provider} ${modelId}`)
    }
  }
  return out.slice(0, 6)
}

function authEnvNames(provider) {
  const auth = provider?.auth ?? {}
  if (!auth.required || !Array.isArray(auth.env)) {
    return []
  }
  return auth.env.map((name) => String(name ?? "").trim()).filter((name) => name !== "")
}

function resolvedKeySource(envNames, dotenv) {
  for (const name of envNames) {
    const live = String(process.env[name] ?? "").trim()
    if (live !== "") {
      return { name, source: "process environment" }
    }
    const fileValue = String(dotenv.values[name] ?? "").trim()
    if (fileValue !== "") {
      return { name, source: dotenv.sources[name] ?? "dotenv" }
    }
  }
  return null
}

function candidateStatus(repoRoot) {
  return dotenvCandidatePaths(repoRoot).map((file) => {
    const status = fs.existsSync(file) ? "found" : "missing"
    return `  - ${file} (${status})`
  })
}

function canonicalEnvPath(repoRoot) {
  if (process.env.HOME) {
    return path.join(process.env.HOME, "projects", "burin-code", ".env")
  }
  return path.join(repoRoot, ".env")
}

function localModelByPrefix(model) {
  return /^(local[-:]|ollama:|lmstudio:|vllm:|llamacpp:)/.test(String(model ?? "").trim())
}

function resolveExplicitProviderRoute(catalog, resolved, explicitProvider, requestedModel) {
  const providerId = String(explicitProvider ?? "").trim()
  if (providerId === "") {
    return resolved
  }
  const provider = providerById(catalog, providerId)
  if (!provider) {
    fail(`provider-key-preflight: --provider ${providerId} is not declared in the bundled provider catalog.`, 2)
  }
  const finalProvider = String(provider.id ?? providerId).trim()
  const candidate = modelByProviderAndId(catalog, finalProvider, resolved.modelId)
  if (candidate) {
    return { provider: finalProvider, modelId: candidate.id }
  }
  if (sameCatalogId(finalProvider, resolved.provider)) {
    return { provider: finalProvider, modelId: resolved.modelId }
  }
  fail(
    [
      `provider-key-preflight: --model ${requestedModel} resolves to ${resolved.provider}:${resolved.modelId},`,
      `but --provider ${finalProvider} would dispatch ${finalProvider}:${resolved.modelId},`,
      "which is not declared in the bundled provider catalog.",
      "Use a provider-native model alias/id such as or-sonnet46 for OpenRouter,",
      "or unset BURIN_EVAL_SMART_PROVIDER so the alias provider is used.",
    ].join(" "),
    2,
  )
}

/**
 * What the GENERATED selector projection says about this selector.
 *
 * The projection is authored by the Rust resolver that owns the selector grammar,
 * so it is the answer the run itself will resolve. This file keeps its own
 * resolution too, and the two are COMPARED rather than one silently preferred:
 * a disagreement means the preflight is validating a different provider than the
 * run bills, which is exactly the defect that let a preflight pass on
 * OPENAI_API_KEY for a run OpenRouter served (bc#8364).
 *
 * THREE ABSENCES, told apart. `{ state: "unlisted" }` is a MEASURED absence the
 * projection is entitled to: it was read and simply does not name this selector,
 * which is ordinary and expected for a verbatim `provider:model` spelling the
 * catalog never declared. `{ state: "stale" }` is a measured absence the
 * projection is NOT entitled to: the catalog declares this selector, so the
 * generator enumerates it, and a row that is not there means the artifact was
 * built from an older catalog or the resolver refuses a selector this file
 * accepts. Either way there is no answer to compare against. `{ state:
 * "unreadable" }` is no measurement at all — the generated artifact is missing
 * or corrupt. Collapsing any of these to null let a preflight run with the
 * comparison silently disabled and report the same clean exit as one that
 * actually agreed.
 *
 * Availability is part of the resolver's answer too. A row whose `status` is
 * not `ok` is `{ state: "unavailable" }`, even when its provider and model id
 * match this file's lookup. Retired rows deliberately retain that historical
 * route in the artifact, but the resolver refuses them for new runs; treating
 * the retained route as usable would make credential presence overrule the
 * resolver's availability decision.
 */
/**
 * Would the projection's generator have enumerated this selector?
 *
 * `declared_selectors` in crates/burin-tui/util/src/model_catalog_selector_routes.rs
 * walks the catalog structurally — variant ids, alias names, alias target ids,
 * model ids, model aliases, and the `provider/name` spelling of each — and asks
 * the resolver about every one of them. The `provider:model` arm is deliberately
 * absent there because it is verbatim.
 *
 * This mirrors that ENUMERATION, not the resolution. The grammar stays owned by
 * the Rust resolver and is still read from the artifact; what this answers is
 * whether the artifact owed this selector a row, which is what turns a missing
 * row from "nothing to compare" into "the comparison is broken". Without it the
 * mandatory read is satisfiable by any readable file, including an empty one.
 */
function catalogDeclaresSelector(catalog, requested) {
  const wanted = String(requested ?? "").trim()
  if (wanted === "") {
    return false
  }
  const names = []
  const push = (value) => {
    const trimmed = String(value ?? "").trim()
    if (trimmed !== "") {
      names.push(trimmed)
    }
  }
  for (const variant of catalog.variants ?? []) {
    push(variant.id)
  }
  for (const alias of catalog.aliases ?? []) {
    push(alias.name)
    push(alias.model_id)
    push(`${alias.provider ?? ""}/${alias.name ?? ""}`)
  }
  for (const model of catalog.models ?? []) {
    push(model.id)
    push(`${model.provider ?? ""}/${model.id ?? ""}`)
    for (const alias of model.aliases ?? []) {
      push(alias)
      push(`${model.provider ?? ""}/${alias ?? ""}`)
    }
  }
  return names.includes(wanted)
}

function projectionRoute(repoRoot, catalog, requested) {
  const at = selectorRoutesPath(repoRoot)
  let routes = null
  try {
    routes = readSelectorRoutesProjection(repoRoot).routes
  } catch (error) {
    return { state: "unreadable", at, why: String(error?.message ?? error) }
  }
  const row = routes.find((entry) => String(entry.selector ?? "") === requested)
  if (!row) {
    return { state: catalogDeclaresSelector(catalog, requested) ? "stale" : "unlisted", at }
  }
  const route = { provider: String(row.provider ?? ""), modelId: String(row.modelId ?? "") }
  const status = String(row.status ?? "")
  if (status !== "ok") {
    return {
      state: "unavailable",
      at,
      route,
      status: status === "" ? "missing" : status,
      supersededBy: String(row.supersededBy ?? "").trim(),
    }
  }
  return {
    state: "declared",
    at,
    route,
  }
}

function routeKeyHint(catalog, route) {
  const names = authEnvNames(providerById(catalog, route.provider))
  const keys = names.length > 0 ? names.join(" or ") : "no provider key"
  return `${route.provider}:${route.modelId} (needs ${keys})`
}

function fail(message, code = 1) {
  console.error(message)
  process.exit(code)
}

const args = parseArgs(process.argv.slice(2))
const repoRoot = path.resolve(args["repo-root"] || process.cwd())
const model = String(args.model ?? "").trim()
const explicitProvider = String(args.provider ?? "").trim()
if (model === "") {
  fail("provider-key-preflight: --model is required", 2)
}

let catalog
try {
  catalog = readCatalog(repoRoot)
} catch (error) {
  if (localModelByPrefix(model)) {
    console.error("provider-key-preflight: local model - no provider key required")
    process.exit(0)
  }
  fail(
    `provider-key-preflight: could not read provider catalog at ${catalogPath(repoRoot)}: ${error.message}`,
    2,
  )
}

const resolved = resolveCatalogModel(catalog, model)
if (!resolved) {
  if (localModelByPrefix(model)) {
    console.error("provider-key-preflight: local model - no provider key required")
    process.exit(0)
  }
  const suggestions = suggestCatalogRoutes(catalog, model)
  const hint = suggestions.length > 0 ? `\nDid you mean: ${suggestions.join(", ")}?` : ""
  fail(
    `provider-key-preflight: --model ${model} does not resolve to any provider in the bundled catalog at ${catalogPath(repoRoot)}.${hint}`,
    2,
  )
}

// The preflight and the run must not follow different grammars. The generated
// projection is authored by the resolver the run uses, so a disagreement here is
// a check validating a provider the run will not bill.
const projection = projectionRoute(repoRoot, catalog, model)
if (projection.state === "unreadable") {
  fail(
    [
      "provider-key-preflight: the generated selector projection could not be read, so this check",
      "cannot compare its own answer against the resolver the run uses.",
      `  at:     ${projection.at}`,
      `  reason: ${projection.why}`,
      "Regenerate it before measuring. Continuing here would exit 0 with the comparison silently",
      "disabled, which looks exactly like the two agreeing.",
    ].join("\n"),
    2,
  )
}
if (projection.state === "stale") {
  fail(
    [
      `provider-key-preflight: the bundled catalog declares ${model}, so the generated selector`,
      "projection owes it a row, and there is none. This check has nothing to compare its own",
      "answer against for the one selector the run will use.",
      `  at:       ${projection.at}`,
      `  selector: ${model}`,
      "Either the projection was generated from an older catalog, or the resolver refuses this",
      "selector while this check accepts it — the second is the disagreement the comparison exists",
      "to catch. Regenerate the artifact with generate-selector-routes before measuring.",
      "Exiting 0 here would look exactly",
      "like the two agreeing.",
    ].join("\n"),
    2,
  )
}
if (projection.state === "unavailable") {
  fail(
    [
      `provider-key-preflight: the generated selector projection refuses ${model}, so this check`,
      "cannot report its provider ready for a run the resolver will reject.",
      `  route:         ${projection.route.provider}:${projection.route.modelId}`,
      `  status:        ${projection.status}`,
      ...(projection.supersededBy === ""
        ? []
        : [`  superseded by: ${projection.supersededBy}`]),
      `  at:            ${projection.at}`,
      "Choose an active selector before checking credentials. A present key cannot make a retired",
      "or otherwise unavailable generated route selectable.",
    ].join("\n"),
    2,
  )
}
const declared = projection.state === "declared" ? projection.route : null
if (
  declared &&
  !(sameCatalogId(declared.provider, resolved.provider) && sameCatalogId(declared.modelId, resolved.modelId))
) {
  fail(
    [
      `provider-key-preflight: --model ${model} resolves two different ways, so this check cannot say which key the run needs.`,
      `  this preflight:                 ${routeKeyHint(catalog, resolved)}`,
      `  selector-routes.generated.json: ${routeKeyHint(catalog, declared)}`,
      "The projection is authored by the resolver the run itself uses. Regenerate it, or fix the",
      "disagreement, before measuring: a green preflight here would be validating the wrong account.",
    ].join("\n"),
    2,
  )
}

const route = resolveExplicitProviderRoute(catalog, resolved, explicitProvider, model)

// `--print-resolved`: emit the resolved provider+model to STDOUT (distinct from
// the human-readable stderr diagnostics) so a caller can capture the concrete
// route for a downstream serve-probe. An alias like `sonnet` / `or-sonnet46`
// resolves here to its catalog provider:model, so the serve-probe dispatches the
// EXACT route the gate will use rather than re-deriving it.
if (args["print-resolved"] !== undefined) {
  console.log(`RESOLVED ${route.provider} ${route.modelId}`)
}

const provider = providerById(catalog, route.provider)
const envNames = authEnvNames(provider)
if (envNames.length === 0) {
  const authentication = provider?.auth?.required
    ? "authentication deferred to the provider SDK; Harn checks credential availability at request time"
    : "requires no provider key"
  console.error(`provider-key-preflight: ${route.provider}:${route.modelId} ${authentication}`)
  process.exit(0)
}

const dotenv = dotenvValues(repoRoot)
const key = resolvedKeySource(envNames, dotenv)
if (key) {
  console.error(
    `provider-key-preflight: ${model} resolves to ${route.provider}:${route.modelId}; ${key.name} present via ${key.source}`,
  )
  process.exit(0)
}

const envLabel = envNames.join(" or ")
fail(
  [
    `provider-key-preflight: --model ${model} resolves to ${route.provider}:${route.modelId}, but ${envLabel} is not set.`,
    "Searched provider env files:",
    ...candidateStatus(repoRoot),
    `Set ${envLabel} in the process environment or ${canonicalEnvPath(repoRoot)}, or pass BURIN_EVAL_ENV_FILE=/path/to/.env.`,
  ].join("\n"),
)
