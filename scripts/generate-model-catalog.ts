// Generate Burin's provider/model catalog artifacts through Harn.
//
// Harn owns the normalized provider catalog contract. Burin keeps
// Sources/BurinCore/Resources/providers.toml as a product-local overlay for
// current aliases, local models, and private/internal routes, then vendors the
// generated Harn artifacts consumed by Swift, the TUI, server, eval dashboard,
// and the site. TypeScript packages load the JSON artifact directly and share
// Harn's generated .d.ts declarations plus one generated runtime identity guard,
// so schema bumps cannot strand hand-maintained validators on an older version.
//
// provider-catalog.json (bundled as a BurinCore resource and read from disk by
// the Rust TUI) is the single vendored copy of the catalog data. The generated
// Swift binding carries only the Codable schema types; ProviderRegistry decodes
// the bundled JSON at runtime instead of an embedded string literal.

import { execFileSync, spawn } from "node:child_process"
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs"
import { tmpdir } from "node:os"
import { dirname, resolve } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"

import {
  generatedSwiftCatalogMarkers,
  resolveProviderCatalogExportCommand,
} from "./lib/harn-provider-catalog-command.ts"
import { manifestCapabilities, runtimeManifestWithCapabilities } from "./lib/harn-manifest-capabilities.ts"
import {isRecord} from "./lib/gh.ts"
interface CopyTarget {
  source: string
  destination: string
}

interface CatalogToolSupport {
  native?: boolean
  preferred_format?: string
  parity?: string
}

interface CatalogModel {
  id: string
  provider: string
  tool_support?: CatalogToolSupport
  /** The provider's announced retirement date, when the catalog records one. */
  sunset_date?: string
}

interface CatalogAlias {
  name: string
  model_id: string
  provider: string
  tool_format?: string
}

export interface ProviderCatalogForRouteSafetyComparison {
  models?: CatalogModel[]
  aliases?: CatalogAlias[]
}

export interface StrictNativeRouteBypass {
  source: "capabilities overlay" | "alias pin"
  provider: string
  modelId: string
  alias?: string
  base: CatalogToolSupport
  overlay: CatalogToolSupport
}

const __filename = fileURLToPath(import.meta.url)
const __dirname = dirname(__filename)
const repoRoot = resolve(__dirname, "..")
const harn = resolve(repoRoot, "scripts/harnw")
const overlayPath = resolve(repoRoot, "Sources/BurinCore/Resources/providers.toml")
const manifestPath = resolve(repoRoot, "harn.toml")
const overrideDeclarationsPath = resolve(
  repoRoot,
  "Sources/BurinCore/Resources/provider-catalog-overrides.json",
)
const artifactDir = resolve(repoRoot, "Sources/BurinCore/Resources/provider-catalog")
const liveParityPipeline = resolve(repoRoot, "Sources/BurinCore/Resources/pipelines/mode/auto.harn")

const copyTargets: CopyTarget[] = [
  {
    source: "harn-runtime.toml",
    destination: "Sources/BurinCore/Resources/harn-runtime.toml",
  },
  {
    source: "HarnProviderCatalog.swift",
    destination: "Sources/BurinCore/Providers/HarnProviderCatalog.generated.swift",
  },
]

function generate(outputDir: string, includeCapabilitiesOverlay = true): void {
  const exportCommand = resolveProviderCatalogExportCommand(harn, repoRoot)
  const args = [...exportCommand, "--overlay", overlayPath]
  if (includeCapabilitiesOverlay) {
    const capabilitiesOverlayPath = resolve(outputDir, "burin-capabilities-overlay.toml")
    writeCapabilitiesOverlayFromManifest(capabilitiesOverlayPath)
    args.push("--capabilities-overlay", capabilitiesOverlayPath)
  }
  args.push("--output-dir", outputDir)
  execFileSync(
    harn,
    args,
    { cwd: repoRoot, stdio: "inherit" },
  )
  writeProviderCatalogRuntimeGuard(outputDir)
  normalizeGeneratedTextArtifacts(outputDir)
  assertSwiftCatalogIsTypeOnly(resolve(outputDir, "HarnProviderCatalog.swift"))
  repairSwiftCatalogDecoders(resolve(outputDir, "HarnProviderCatalog.swift"))
  patchSwiftCatalogLintHeader(resolve(outputDir, "HarnProviderCatalog.swift"))
  writeFileSync(resolve(outputDir, "harn-runtime.toml"), runtimeManifestWithCapabilities(
    readFileSync(manifestPath, "utf8"),
    readFileSync(resolve(repoRoot, "Sources/BurinCore/Resources/harn-runtime.toml"), "utf8"),
  ))
}

interface ProviderCatalogIdentity {
  schema_version: number
  schema: string
}

function providerCatalogIdentity(value: unknown): ProviderCatalogIdentity {
  if (!isRecord(value)) {
    throw new Error("generated provider catalog must be an object")
  }
  if (!Number.isSafeInteger(value.schema_version) || (value.schema_version as number) <= 0) {
    throw new Error("generated provider catalog schema_version must be a positive integer")
  }
  return {
    schema_version: value.schema_version as number,
    schema: requiredCatalogString(value.schema, "generated provider catalog.schema"),
  }
}

export function renderProviderCatalogRuntimeGuard(value: unknown): string {
  const identity = providerCatalogIdentity(value)
  return `// GENERATED by scripts/generate-model-catalog.ts - do not edit by hand.
// Runtime identity and top-level shape guard for Harn's generated catalog.

import type { HarnProviderCatalog } from "./harn-provider-catalog"

export const HARN_PROVIDER_CATALOG_SCHEMA_VERSION = ${identity.schema_version} as const
export const HARN_PROVIDER_CATALOG_SCHEMA = ${JSON.stringify(identity.schema)} as const

export function isHarnProviderCatalog(value: unknown): value is HarnProviderCatalog {
  if (!isRecord(value)) {
    return false
  }
  return (
    value["schema_version"] === HARN_PROVIDER_CATALOG_SCHEMA_VERSION &&
    value["schema"] === HARN_PROVIDER_CATALOG_SCHEMA &&
    typeof value["generated_by"] === "string" &&
    Array.isArray(value["providers"]) &&
    Array.isArray(value["models"]) &&
    Array.isArray(value["aliases"]) &&
    Array.isArray(value["variants"]) &&
    Array.isArray(value["families"]) &&
    (value["routing_routes"] === undefined || Array.isArray(value["routing_routes"])) &&
    isStringRecord(value["qc_defaults"])
  )
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

function isStringRecord(value: unknown): value is Record<string, string> {
  if (!isRecord(value)) {
    return false
  }
  return Object.values(value).every((entry) => typeof entry === "string")
}
`
}

function writeProviderCatalogRuntimeGuard(outputDir: string): void {
  const catalog = JSON.parse(readFileSync(resolve(outputDir, "provider-catalog.json"), "utf8")) as unknown
  writeFileSync(resolve(outputDir, "provider-catalog-runtime.ts"), renderProviderCatalogRuntimeGuard(catalog))
}

function copyGenerated(outputDir: string): void {
  for (const target of copyTargets) {
    const destination = resolve(repoRoot, target.destination)
    mkdirSync(dirname(destination), { recursive: true })
    copyFileSync(resolve(outputDir, target.source), destination)
  }
}

function writeCapabilitiesOverlayFromManifest(destination: string): void {
  const output = [
    "# GENERATED by scripts/generate-model-catalog.ts from harn.toml [capabilities].",
    "# This temporary file is not committed.",
    "",
    manifestCapabilities(readFileSync(manifestPath, "utf8"), true),
  ].join("\n")
  writeFileSync(destination, output)
}

function normalizeGeneratedTextArtifacts(outputDir: string): void {
  for (const file of [
    "HarnProviderCatalog.swift",
    "provider-catalog.json",
    "provider-catalog.schema.json",
    "harn-provider-catalog.d.ts",
    "provider-catalog-runtime.ts",
  ]) {
    const path = resolve(outputDir, file)
    writeFileSync(path, `${readFileSync(path, "utf8").trimEnd()}\n`)
  }
}

function patchSwiftCatalogLintHeader(path: string): void {
  const source = readFileSync(path, "utf8")
  if (source.includes("// swiftlint:disable file_length")) {
    return
  }
  const marker = generatedSwiftCatalogMarkers.find((candidate) => source.startsWith(candidate))
  if (marker === undefined) {
    console.warn(`${path}: generated Swift header marker not found - skipping SwiftLint header`)
    return
  }
  writeFileSync(path, `${marker}// swiftlint:disable file_length\n${source.slice(marker.length)}`)
}

// Harn's Swift catalog emitter writes each struct's stored properties and its
// custom `init(from:)` as two parallel literal lists, so a property added to one
// list without the other yields a file that declares a `let` the decoder never
// assigns. That file does not compile, and patching it by hand puts a generated
// artifact permanently out of sync with its generator.
//
// This repairs the vendored copy structurally: any declared optional property a
// decoder misses is decoded through its own CodingKey, in declaration order, so
// the repaired text is the text the emitter would have written. It fails closed
// on anything it cannot derive rather than emitting a file that will not build.
//
// Retire this once .harn-version reaches a release containing the upstream fix
// (harn PR #8051); the function is then a no-op that costs one pass over the file.
function repairSwiftCatalogDecoders(path: string): void {
  const source = readFileSync(path, "utf8")
  const repairs: { at: number; text: string }[] = []
  for (const match of source.matchAll(/public struct (\w+): Codable[^{]*\{/g)) {
    const structName = match[1]
    const bodyStart = match.index + match[0].length
    const bodyEnd = matchingBraceIndex(source, bodyStart)
    const body = source.slice(bodyStart, bodyEnd)
    const initStart = body.indexOf("public init(from decoder: Decoder) throws {")
    if (initStart < 0) {
      continue
    }
    const declared = [...body.slice(0, initStart).matchAll(/^ {4}public let (\w+): (.+)$/gm)]
      .map((entry) => ({ name: entry[1], type: entry[2].trim() }))
    const initBody = body.slice(initStart)
    const assigned = new Set(
      [...initBody.matchAll(/^ {8}(\w+) = try /gm)].map((entry) => entry[1]),
    )
    const codingKeys = new Set(
      [...body.matchAll(/^ {8}case (\w+)(?: = "[^"]*")?$/gm)].map((entry) => entry[1]),
    )
    // Anchor every insertion to the assignment of the nearest earlier property
    // that the decoder already handles, so repaired lines land in declaration
    // order instead of at the end of the initializer.
    let anchorName: string | undefined
    for (const property of declared) {
      if (assigned.has(property.name)) {
        anchorName = property.name
        continue
      }
      if (!property.type.endsWith("?")) {
        throw new Error(
          `${path}: ${structName}.${property.name} is not decoded and is not optional; ` +
            "update Harn's Swift catalog emitter before vendoring this artifact",
        )
      }
      if (!codingKeys.has(property.name)) {
        throw new Error(
          `${path}: ${structName}.${property.name} is not decoded and has no CodingKey; ` +
            "update Harn's Swift catalog emitter before vendoring this artifact",
        )
      }
      const line =
        `        ${property.name} = try container.decodeIfPresent(` +
        `${property.type.slice(0, -1)}.self, forKey: .${property.name})\n`
      const anchorMatch =
        anchorName === undefined
          ? "let container = try decoder.container(keyedBy: CodingKeys.self)"
          : initBody.match(new RegExp(`^ {8}${anchorName} = try .+$`, "m"))?.[0]
      const anchorOffset =
        anchorMatch === undefined ? -1 : initBody.indexOf(`${anchorMatch}\n`)
      if (anchorOffset < 0) {
        throw new Error(`${path}: cannot place a decoder repair for ${structName}.${property.name}`)
      }
      const anchorLine = `${anchorMatch}\n`
      repairs.push({ at: bodyStart + initStart + anchorOffset + anchorLine.length, text: line })
      anchorName = property.name
    }
  }
  if (repairs.length === 0) {
    return
  }
  let repaired = source
  for (const repair of [...repairs].sort((left, right) => right.at - left.at)) {
    repaired = repaired.slice(0, repair.at) + repair.text + repaired.slice(repair.at)
  }
  writeFileSync(path, repaired)
}

function matchingBraceIndex(source: string, start: number): number {
  let depth = 1
  for (let index = start; index < source.length; index += 1) {
    if (source[index] === "{") {
      depth += 1
    } else if (source[index] === "}") {
      depth -= 1
      if (depth === 0) {
        return index
      }
    }
  }
  throw new Error("unbalanced braces in generated Swift catalog")
}

function assertSwiftCatalogIsTypeOnly(path: string): void {
  const source = readFileSync(path, "utf8")
  if (source.includes("public let harnProviderCatalogJSON")) {
    throw new Error(
      `${path}: HarnProviderCatalog.swift must be type-only; update Harn before vendoring catalog artifacts`,
    )
  }
}

function filesEqual(left: string, right: string): boolean {
  return existsSync(left) && existsSync(right) && readFileSync(left, "utf8") === readFileSync(right, "utf8")
}

// Catalog data, schema, and TypeScript declarations are vendored under
// Resources/provider-catalog. The Swift binding is copied straight to its
// destination and carries only Codable schema types, so the app bundle ships one
// data source of truth.
const artifactFiles = [
  "provider-catalog.json",
  "provider-catalog.schema.json",
  "harn-provider-catalog.d.ts",
  "provider-catalog-runtime.ts",
]

function checkGenerated(outputDir: string): string[] {
  const stale: string[] = []
  for (const file of artifactFiles) {
    const expected = resolve(outputDir, file)
    const actual = resolve(artifactDir, file)
    if (!filesEqual(expected, actual)) {
      stale.push(actual)
    }
  }

  for (const target of copyTargets) {
    const expected = resolve(outputDir, target.source)
    const actual = resolve(repoRoot, target.destination)
    if (!filesEqual(expected, actual)) {
      stale.push(actual)
    }
  }
  return stale
}

function canonicalJSON(value: unknown): unknown {
  if (Array.isArray(value)) {
    return value.map(canonicalJSON)
  }
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value)
        .sort(([left], [right]) => left.localeCompare(right))
        .map(([key, nested]) => [key, canonicalJSON(nested)]),
    )
  }
  return value
}

const STRICT_NON_NATIVE_PARITIES = new Set(["text_only", "native_unreliable"])

function normalized(value: string | undefined): string {
  return (value ?? "").trim().toLowerCase()
}

function isStrictNonNativeRoute(toolSupport: CatalogToolSupport | undefined): boolean {
  return (
    toolSupport?.native === false || STRICT_NON_NATIVE_PARITIES.has(normalized(toolSupport?.parity))
  )
}

function broadensToNative(
  base: CatalogToolSupport | undefined,
  overlay: CatalogToolSupport | undefined,
): boolean {
  return (
    (base?.native !== true && overlay?.native === true) ||
    (normalized(base?.preferred_format) !== "native" && normalized(overlay?.preferred_format) === "native")
  )
}

function modelRouteKey(provider: string, modelId: string): string {
  return `${provider}\u0000${modelId}`
}

function requiredCatalogString(value: unknown, path: string): string {
  if (typeof value !== "string" || value.trim().length === 0) {
    throw new Error(`${path} must be a non-empty string`)
  }
  return value
}

function optionalCatalogString(value: unknown, path: string): string | undefined {
  if (value === undefined) {
    return undefined
  }
  return requiredCatalogString(value, path)
}

function optionalCatalogBoolean(value: unknown, path: string): boolean | undefined {
  if (value === undefined) {
    return undefined
  }
  if (typeof value !== "boolean") {
    throw new Error(`${path} must be a boolean`)
  }
  return value
}

function parseToolSupport(value: unknown, path: string): CatalogToolSupport | undefined {
  if (value === undefined) {
    return undefined
  }
  if (!isRecord(value)) {
    throw new Error(`${path} must be an object`)
  }
  return {
    native: optionalCatalogBoolean(value.native, `${path}.native`),
    preferred_format: optionalCatalogString(value.preferred_format, `${path}.preferred_format`),
    parity: optionalCatalogString(value.parity, `${path}.parity`),
  }
}

function parseCatalogModel(value: unknown, path: string): CatalogModel {
  if (!isRecord(value)) {
    throw new Error(`${path} must be an object`)
  }
  const deprecation = isRecord(value.deprecation) ? value.deprecation : undefined
  const sunset = optionalCatalogString(deprecation?.sunset_date, `${path}.deprecation.sunset_date`)
  return {
    provider: requiredCatalogString(value.provider, `${path}.provider`),
    id: requiredCatalogString(value.id, `${path}.id`),
    tool_support: parseToolSupport(value.tool_support, `${path}.tool_support`),
    ...(sunset === undefined ? {} : { sunset_date: sunset }),
  }
}

/**
 * Whether an announced retirement date has already passed.
 *
 * A route is allowed to be deprecated and still served: the catalog keeps
 * retired rows on purpose, because model identity is part of the eval pairing
 * key and historical entries must keep resolving. What is NOT allowed is an
 * alias sitting on a route whose announced sunset has come and gone, because
 * that alias resolves to a call the provider will refuse, and the way that
 * surfaces is a provider reported unreachable rather than a named refusal.
 *
 * Unparseable is not past. A date this cannot read is reported by the caller
 * as a malformed catalog rather than waved through as current.
 */
export function sunsetHasPassed(sunset: string, today: Date): boolean | "unreadable" {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(sunset)) {
    return "unreadable"
  }
  const parsed = Date.parse(`${sunset}T23:59:59Z`)
  if (Number.isNaN(parsed)) {
    return "unreadable"
  }
  return parsed < today.getTime()
}

function parseCatalogAlias(value: unknown, path: string): CatalogAlias {
  if (!isRecord(value)) {
    throw new Error(`${path} must be an object`)
  }
  return {
    name: requiredCatalogString(value.name, `${path}.name`),
    model_id: requiredCatalogString(value.model_id, `${path}.model_id`),
    provider: requiredCatalogString(value.provider, `${path}.provider`),
    tool_format: optionalCatalogString(value.tool_format, `${path}.tool_format`),
  }
}

// The generator compares two untyped JSON files produced by different Harn
// invocations. Validate their routing identity before comparing policy so a
// malformed or empty artifact cannot erase every route from the safety check.
export function parseCatalogForRouteSafetyComparison(
  value: unknown,
  source: string,
): ProviderCatalogForRouteSafetyComparison {
  if (!isRecord(value)) {
    throw new Error(`${source} catalog must be an object`)
  }
  if (!Array.isArray(value.models) || value.models.length === 0) {
    throw new Error(`${source}.models must be a non-empty array`)
  }
  const routeKeys = new Set<string>()
  const modelsByRouteKey = new Map<string, CatalogModel>()
  const models = value.models.map((model, index) => {
    const parsed = parseCatalogModel(model, `${source}.models[${index}]`)
    const key = modelRouteKey(parsed.provider, parsed.id)
    if (routeKeys.has(key)) {
      throw new Error(`${source}.models contains duplicate route ${parsed.provider}/${parsed.id}`)
    }
    routeKeys.add(key)
    modelsByRouteKey.set(key, parsed)
    return parsed
  })

  if (value.aliases !== undefined && !Array.isArray(value.aliases)) {
    throw new Error(`${source}.aliases must be an array when present`)
  }
  const aliasNames = new Set<string>()
  const aliases = (value.aliases ?? []).map((alias, index) => {
    const parsed = parseCatalogAlias(alias, `${source}.aliases[${index}]`)
    if (aliasNames.has(parsed.name)) {
      throw new Error(`${source}.aliases contains duplicate name ${parsed.name}`)
    }
    if (!routeKeys.has(modelRouteKey(parsed.provider, parsed.model_id))) {
      throw new Error(
        `${source}.aliases contains dangling route ${parsed.name} -> ${parsed.provider}/${parsed.model_id}`,
      )
    }
    // THE SAME DEFECT ONE STEP EARLIER. A dangling route is what an alias on a
    // retired model becomes once the baseline drops the row, and the drop is
    // the last event, not the first: the row carries its announced sunset date
    // for weeks beforehand. Refusing here names the alias while the catalog can
    // still say what replaced it, instead of waiting for the row to vanish and
    // reporting a route nobody can look up.
    const sunset = modelsByRouteKey.get(modelRouteKey(parsed.provider, parsed.model_id))?.sunset_date
    if (sunset !== undefined) {
      const passed = sunsetHasPassed(sunset, new Date())
      if (passed === "unreadable") {
        throw new Error(
          `${source}.models[${parsed.provider}/${parsed.model_id}].deprecation.sunset_date is not a YYYY-MM-DD date (got ${JSON.stringify(sunset)})`,
        )
      }
      if (passed) {
        throw new Error(
          `${source}.aliases names ${parsed.name} -> ${parsed.provider}/${parsed.model_id}, whose announced sunset ${sunset} has passed; point the alias at the route that replaced it`,
        )
      }
    }
    aliasNames.add(parsed.name)
    return parsed
  })
  return { models, aliases }
}

// Catalog fields that are a protocol contract Harn owns and measured, as
// opposed to product presentation (display names, aliases, tiers) Burin is
// free to shape. A product override of one of these changes how the wire runs,
// so it must be a decision someone made on purpose and can defend — not a side
// effect of writing a full capability block that restated a default.
//
// Deliberately narrow. Widening the list is a one-line change plus the
// declarations the new field needs; starting wide would have meant ~180
// declarations for metadata nobody disputes.
const HARN_OWNED_MODEL_FIELDS = ["tool_support", "format_preferences"] as const

/**
 * One product override of a Harn-owned catalog field, declared with the reason
 * it exists. `harn` and `burin` record the values at declaration time, so a
 * later Harn change that silently agrees with (or invalidates) the override
 * fails the gate instead of passing unnoticed.
 */
export interface CatalogOverrideDeclaration {
  provider: string
  model_id: string
  field: string
  harn: unknown
  burin: unknown
  reason: string
  owner: string
}

export interface CatalogDivergenceFinding {
  kind: "undeclared" | "misdeclared" | "obsolete"
  provider: string
  modelId: string
  field: string
  detail: string
}

function jsonEqual(left: unknown, right: unknown): boolean {
  return JSON.stringify(left ?? null) === JSON.stringify(right ?? null)
}

function renderValue(value: unknown): string {
  return value === undefined ? "unset" : JSON.stringify(value)
}

function declarationKey(provider: string, modelId: string, field: string): string {
  return `${modelRouteKey(provider, modelId)}#${field}`
}

// Flatten one guarded field into its leaves so a declaration names the single
// value that differs (`tool_support.preferred_format`) rather than a whole
// object, which would let an unrelated later change hide inside an existing
// declaration.
function guardedLeaves(model: Record<string, unknown>): Map<string, unknown> {
  const leaves = new Map<string, unknown>()
  for (const field of HARN_OWNED_MODEL_FIELDS) {
    const value = model[field]
    if (value === undefined) {
      continue
    }
    if (!isRecord(value)) {
      leaves.set(field, value)
      continue
    }
    for (const [leaf, leafValue] of Object.entries(value)) {
      leaves.set(`${field}.${leaf}`, leafValue)
    }
  }
  return leaves
}

function rawModelsByRoute(catalog: unknown): Map<string, Record<string, unknown>> {
  const routes = new Map<string, Record<string, unknown>>()
  if (!isRecord(catalog) || !Array.isArray(catalog.models)) {
    return routes
  }
  for (const model of catalog.models) {
    if (!isRecord(model) || typeof model.provider !== "string" || typeof model.id !== "string") {
      continue
    }
    routes.set(modelRouteKey(model.provider, model.id), model)
  }
  return routes
}

/**
 * Compare the catalog Harn generates on its own against the one Burin's
 * capability overlay produces, and report every Harn-owned field where they
 * disagree without a matching declaration.
 *
 * Three ways to fail, all of them a real disagreement between the tree and
 * reality: an undeclared divergence, a declaration whose recorded values no
 * longer match what the two catalogs say, and a declaration for a route/field
 * that no longer diverges at all. The third matters most in practice — it is
 * how a stale override gets noticed after Harn adopts the same value upstream.
 *
 * Routes only one catalog knows are not compared: a product-local route
 * (ollama, mlx, private) has no Harn value to disagree with.
 */
export function findUndeclaredCatalogDivergences(
  base: unknown,
  overlay: unknown,
  declarations: CatalogOverrideDeclaration[],
): CatalogDivergenceFinding[] {
  const baseByRoute = rawModelsByRoute(base)
  const overlayByRoute = rawModelsByRoute(overlay)
  const byKey = new Map<string, CatalogOverrideDeclaration>()
  const findings: CatalogDivergenceFinding[] = []

  for (const declaration of declarations) {
    const key = declarationKey(declaration.provider, declaration.model_id, declaration.field)
    if (byKey.has(key)) {
      findings.push({
        kind: "misdeclared",
        provider: declaration.provider,
        modelId: declaration.model_id,
        field: declaration.field,
        detail: "declared twice; keep one entry per route and field",
      })
      continue
    }
    byKey.set(key, declaration)
    if (declaration.reason.trim() === "" || declaration.owner.trim() === "") {
      findings.push({
        kind: "misdeclared",
        provider: declaration.provider,
        modelId: declaration.model_id,
        field: declaration.field,
        detail: "declaration needs a non-empty reason and owner",
      })
    }
  }

  const matched = new Set<string>()
  for (const [route, overlayModel] of overlayByRoute) {
    const baseModel = baseByRoute.get(route)
    if (baseModel === undefined) {
      continue
    }
    const baseLeaves = guardedLeaves(baseModel)
    const overlayLeaves = guardedLeaves(overlayModel)
    const provider = String(overlayModel.provider)
    const modelId = String(overlayModel.id)
    for (const field of new Set([...baseLeaves.keys(), ...overlayLeaves.keys()])) {
      const harnValue = baseLeaves.get(field)
      const burinValue = overlayLeaves.get(field)
      if (jsonEqual(harnValue, burinValue)) {
        continue
      }
      const key = declarationKey(provider, modelId, field)
      const declaration = byKey.get(key)
      if (declaration === undefined) {
        findings.push({
          kind: "undeclared",
          provider,
          modelId,
          field,
          detail: `Harn ${renderValue(harnValue)} -> product ${renderValue(burinValue)}`,
        })
        continue
      }
      matched.add(key)
      if (!jsonEqual(declaration.harn, harnValue) || !jsonEqual(declaration.burin, burinValue)) {
        findings.push({
          kind: "misdeclared",
          provider,
          modelId,
          field,
          detail:
            `declared Harn ${renderValue(declaration.harn)} -> product ${renderValue(declaration.burin)}, ` +
            `now Harn ${renderValue(harnValue)} -> product ${renderValue(burinValue)}`,
        })
      }
    }
  }

  for (const [key, declaration] of byKey) {
    if (matched.has(key)) {
      continue
    }
    findings.push({
      kind: "obsolete",
      provider: declaration.provider,
      modelId: declaration.model_id,
      field: declaration.field,
      detail: "declared override no longer diverges from Harn; delete the declaration",
    })
  }
  return findings
}

/** Parse the hand-authored override declarations, failing on a malformed entry. */
export function parseCatalogOverrideDeclarations(
  value: unknown,
  source: string,
): CatalogOverrideDeclaration[] {
  if (!isRecord(value) || !Array.isArray(value.overrides)) {
    throw new Error(`${source} must be an object with an "overrides" array`)
  }
  return value.overrides.map((entry, index) => {
    const path = `${source}.overrides[${index}]`
    if (!isRecord(entry)) {
      throw new Error(`${path} must be an object`)
    }
    return {
      provider: requiredCatalogString(entry.provider, `${path}.provider`),
      model_id: requiredCatalogString(entry.model_id, `${path}.model_id`),
      field: requiredCatalogString(entry.field, `${path}.field`),
      harn: entry.harn,
      burin: entry.burin,
      reason: requiredCatalogString(entry.reason, `${path}.reason`),
      owner: requiredCatalogString(entry.owner, `${path}.owner`),
    }
  })
}

function modelsByRoute(
  catalog: ProviderCatalogForRouteSafetyComparison,
): Map<string, CatalogModel> {
  const routes = new Map<string, CatalogModel>()
  for (const model of catalog.models ?? []) {
    routes.set(modelRouteKey(model.provider, model.id), model)
  }
  return routes
}

// Product capability overlays may describe private/local routes that Harn does
// not know. They must not, however, re-enable native tools for a Harn route
// whose measured catalog contract says native is unavailable or unreliable.
export function findStrictNativeRouteBypasses(
  base: ProviderCatalogForRouteSafetyComparison,
  overlay: ProviderCatalogForRouteSafetyComparison,
): StrictNativeRouteBypass[] {
  const overlayByRoute = modelsByRoute(overlay)

  const bypasses: StrictNativeRouteBypass[] = []
  for (const model of base.models ?? []) {
    if (!isStrictNonNativeRoute(model.tool_support)) {
      continue
    }
    const effective = overlayByRoute.get(modelRouteKey(model.provider, model.id))
    if (effective === undefined || !broadensToNative(model.tool_support, effective.tool_support)) {
      continue
    }
    bypasses.push({
      source: "capabilities overlay",
      provider: model.provider,
      modelId: model.id,
      base: model.tool_support ?? {},
      overlay: effective.tool_support ?? {},
    })
  }

  const baseModelsByRoute = modelsByRoute(base)
  for (const alias of overlay.aliases ?? []) {
    if (alias.tool_format === undefined) {
      continue
    }
    const model = baseModelsByRoute.get(modelRouteKey(alias.provider, alias.model_id))
    if (
      model === undefined ||
      !isStrictNonNativeRoute(model.tool_support) ||
      normalized(alias.tool_format) !== "native"
    ) {
      continue
    }
    bypasses.push({
      source: "alias pin",
      provider: alias.provider,
      modelId: alias.model_id,
      alias: alias.name,
      base: model.tool_support ?? {},
      overlay: { native: true, preferred_format: alias.tool_format },
    })
  }
  return bypasses
}

function readGeneratedCatalog(outputDir: string): ProviderCatalogForRouteSafetyComparison {
  const path = resolve(outputDir, "provider-catalog.json")
  return parseCatalogForRouteSafetyComparison(JSON.parse(readFileSync(path, "utf8")), path)
}

function formatToolSupport(toolSupport: CatalogToolSupport): string {
  return `native=${String(toolSupport.native)}, preferred=${toolSupport.preferred_format ?? "unset"}, parity=${toolSupport.parity ?? "unknown"}`
}

function assertProductConfigurationRespectsHarnRoutes(
  baseOutputDir: string,
  overlayOutputDir: string,
): void {
  const bypasses = findStrictNativeRouteBypasses(
    readGeneratedCatalog(baseOutputDir),
    readGeneratedCatalog(overlayOutputDir),
  )
  if (bypasses.length === 0) {
    return
  }
  const details = bypasses
    .map(
      ({ source, provider, modelId, alias, base, overlay }) =>
        `  ${provider}/${modelId}${alias === undefined ? "" : ` via ${alias}`} (${source}): ` +
        `Harn ${formatToolSupport(base)} -> product ${formatToolSupport(overlay)}`,
    )
    .join("\n")
  throw new Error(
    "product configuration broadens or bypasses a Harn strict non-native route. " +
      "Keep provider protocol reliability in Harn; remove the product override/pin or re-measure and update Harn first.\n" +
      details,
  )
}

// Deliberately separate from the native-bypass check above. That one is a
// prohibition and cannot be waived by declaring it; this one only requires that
// an override be on purpose, recorded, and owned.
function assertCatalogOverridesAreDeclared(baseOutputDir: string, overlayOutputDir: string): void {
  const declarations = parseCatalogOverrideDeclarations(
    JSON.parse(readFileSync(overrideDeclarationsPath, "utf8")),
    overrideDeclarationsPath,
  )
  const findings = findUndeclaredCatalogDivergences(
    JSON.parse(readFileSync(resolve(baseOutputDir, "provider-catalog.json"), "utf8")),
    JSON.parse(readFileSync(resolve(overlayOutputDir, "provider-catalog.json"), "utf8")),
    declarations,
  )
  if (findings.length === 0) {
    return
  }
  const details = findings
    .map(({ kind, provider, modelId, field, detail }) => `  [${kind}] ${provider}/${modelId} ${field}: ${detail}`)
    .join("\n")
  throw new Error(
    "product capability overlay diverges from Harn's catalog on a field Harn owns.\n" +
      "Surface: `harn provider catalog export`, run twice from the repo root, with and without\n" +
      "the capabilities overlay. That is the value the vendored artifact carries, and it is not\n" +
      "the only question you can ask about a route: what the wire actually sends is decided at\n" +
      "dispatch and can be steered away from this value (harn#6755). Asking a route's format from\n" +
      "outside the repo root answers for a different configuration scope and will not match.\n" +
      details +
      "\n\nHarn's generated catalog is authoritative. Either drop the override so the route " +
      "inherits Harn's measured value, or declare it in " +
      `${overrideDeclarationsPath} with the reason it exists and who owns it. ` +
      "A full `[[capabilities.provider.*]]` block restates every field, so an override here is " +
      "often accidental — check whether `extends = true` was intended before writing a reason.",
  )
}

function requestLiveProviderCatalog(): Promise<unknown> {
  return new Promise((resolvePromise, rejectPromise) => {
    const child = spawn(harn, ["serve", "acp", liveParityPipeline], {
      cwd: repoRoot,
      env: {
        ...process.env,
        HARN_PROVIDERS_CONFIG: overlayPath,
      },
      stdio: ["pipe", "pipe", "pipe"],
    })
    let stdout = ""
    let stderr = ""
    let settled = false
    const timer = setTimeout(() => {
      settle(new Error("timed out waiting for live _harn/providerCatalog response"))
    }, 15_000)

    function settle(error: Error | undefined, value?: unknown): void {
      if (settled) {
        return
      }
      settled = true
      clearTimeout(timer)
      child.kill("SIGTERM")
      if (error) {
        rejectPromise(error)
      } else {
        resolvePromise(value)
      }
    }

    child.on("error", (error) => settle(error))
    child.stderr.setEncoding("utf8")
    child.stderr.on("data", (chunk: string) => {
      stderr += chunk
    })
    child.stdout.setEncoding("utf8")
    child.stdout.on("data", (chunk: string) => {
      stdout += chunk
      while (true) {
        const newlineIndex = stdout.search(/\r?\n/)
        if (newlineIndex < 0) {
          return
        }
        const line = stdout.slice(0, newlineIndex).trim()
        stdout = stdout.slice(newlineIndex + (stdout[newlineIndex] === "\r" ? 2 : 1))
        if (line.length === 0) {
          continue
        }
        try {
          const response = JSON.parse(line) as { result?: unknown; error?: unknown }
          if (response.error) {
            settle(new Error(`live _harn/providerCatalog returned ${JSON.stringify(response.error)}`))
            return
          }
          settle(undefined, response.result)
        } catch (error) {
          settle(new Error(`failed to parse live provider catalog response: ${String(error)}`))
        }
      }
    })
    child.on("exit", (code, signal) => {
      if (!settled) {
        settle(
          new Error(
            `harn serve acp exited before provider catalog response (code=${code}, signal=${signal}, stderr=${stderr.trim()})`,
          ),
        )
      }
    })
    child.stdin.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "_harn/providerCatalog",
        params: {},
      })}\n`,
    )
  })
}

async function checkLiveParity(outputDir: string): Promise<string[]> {
  const expected = JSON.parse(readFileSync(resolve(outputDir, "provider-catalog.json"), "utf8")) as unknown
  const actual = await requestLiveProviderCatalog()
  if (JSON.stringify(canonicalJSON(actual)) === JSON.stringify(canonicalJSON(expected))) {
    return []
  }
  return ["live _harn/providerCatalog"]
}

async function main(): Promise<void> {
  const check = process.argv.includes("--check")
  const tempDir = mkdtempSync(resolve(tmpdir(), "burin-provider-catalog-"))
  try {
    const baseDir = resolve(tempDir, "harn-base")
    generate(baseDir, false)
    generate(tempDir)
    assertProductConfigurationRespectsHarnRoutes(baseDir, tempDir)
    assertCatalogOverridesAreDeclared(baseDir, tempDir)
    if (check) {
      const stale = checkGenerated(tempDir)
      stale.push(...(await checkLiveParity(tempDir)))
      if (stale.length === 0) {
        console.log("provider catalog artifacts are up to date")
        return
      }
      for (const path of stale) {
        console.error(`error: generated provider catalog artifact is stale: ${path}`)
      }
      process.exitCode = 1
      return
    }

    mkdirSync(artifactDir, { recursive: true })
    for (const file of artifactFiles) {
      copyFileSync(resolve(tempDir, file), resolve(artifactDir, file))
    }
    copyGenerated(tempDir)
  } finally {
    rmSync(tempDir, { recursive: true, force: true })
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().catch((error: unknown) => {
    console.error(error instanceof Error ? error.message : String(error))
    process.exitCode = 1
  })
}
