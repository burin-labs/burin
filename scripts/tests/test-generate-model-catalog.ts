#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import assert from "node:assert/strict"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

import { isHarnProviderCatalog } from "../../Sources/BurinCore/Resources/provider-catalog/provider-catalog-runtime.ts"
import {
  findStrictNativeRouteBypasses,
  findUndeclaredCatalogDivergences,
  parseCatalogForRouteSafetyComparison,
  sunsetHasPassed,
  parseCatalogOverrideDeclarations,
  renderProviderCatalogRuntimeGuard,
} from "../generate-model-catalog.ts"
import { resolveProviderCatalogExportCommand } from "../lib/harn-provider-catalog-command.ts"
import { manifestCapabilities, runtimeManifestWithCapabilities } from "../lib/harn-manifest-capabilities.ts"

function makeFakeHarn(options: { current: boolean; legacy: boolean }): string {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "generate-model-catalog-harn-"))
  const bin = path.join(root, "harn")
  fs.writeFileSync(
    bin,
    [
      "#!/usr/bin/env node",
      "const args = process.argv.slice(2).join(' ')",
      `const current = ${JSON.stringify(options.current)}`,
      `const legacy = ${JSON.stringify(options.legacy)}`,
      "if (args === 'provider catalog export --help') process.exit(current ? 0 : 2)",
      "if (args === 'providers export --help') process.exit(legacy ? 0 : 2)",
      "console.error(`unexpected fake harn args: ${args}`)",
      "process.exit(64)",
      "",
    ].join("\n"),
  )
  fs.chmodSync(bin, 0o755)
  return bin
}

const cleanupRoots: string[] = []
function track(bin: string): string {
  cleanupRoots.push(path.dirname(bin))
  return bin
}

try {
  const rootManifest = fs.readFileSync(path.resolve(import.meta.dirname, "../../harn.toml"), "utf8")
  const runtimeManifest = fs.readFileSync(path.resolve(import.meta.dirname, "../../Sources/BurinCore/Resources/harn-runtime.toml"), "utf8")
  const capabilityRows = manifestCapabilities(rootManifest)
  const declaredHeaders = rootManifest.match(/^\[\[capabilities\.provider\.[^\]]+\]\]/gm) ?? []
  assert.ok(declaredHeaders.length > 0, "the root manifest must declare product capability rows")
  assert.deepEqual(
    capabilityRows.match(/^\[\[capabilities\.provider\.[^\]]+\]\]/gm) ?? [],
    declaredHeaders,
    "extraction must preserve every declared capability row",
  )
  assert.equal(manifestCapabilities(runtimeManifest), capabilityRows, "packaged runtime carries the complete product overlay")
  assert.equal(runtimeManifestWithCapabilities(rootManifest, runtimeManifest), runtimeManifest, "generation is idempotent")
  assert.throws(() => manifestCapabilities('[package]\nname = "empty"\n'), /does not contain/)
  const changedManifest = rootManifest.replace('model_match = "qwen3.6-plus"', 'model_match = "controlled-drift"')
  assert.notEqual(runtimeManifestWithCapabilities(changedManifest, runtimeManifest), runtimeManifest, "a changed root row makes the packaged projection stale")

  const vendoredCatalog = JSON.parse(
    fs.readFileSync(
      path.resolve(import.meta.dirname, "../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"),
      "utf8",
    ),
  ) as Record<string, unknown>
  assert.equal(isHarnProviderCatalog(vendoredCatalog), true)
  const ollama = (vendoredCatalog.providers as Array<{ id: string; endpoint: Record<string, unknown> }>).find(
    (provider) => provider.id === "ollama",
  )
  assert.ok(ollama, "bundled Ollama route must exist")
  assert.equal(ollama.endpoint.chat_endpoint, "/v1/chat/completions")
  assert.equal(ollama.endpoint.chat_api_adapter, "ollama_openai_compat")
  assert.equal(isHarnProviderCatalog({ ...vendoredCatalog, schema_version: 7 }), false)
  assert.equal(isHarnProviderCatalog({ ...vendoredCatalog, schema: "stale-schema" }), false)

  const runtimeGuard = renderProviderCatalogRuntimeGuard({
    schema_version: 8,
    schema: "https://harnlang.com/schemas/provider-catalog.v8.json",
  })
  assert.match(runtimeGuard, /SCHEMA_VERSION = 8 as const/)
  assert.match(runtimeGuard, /provider-catalog\.v8\.json/)
  assert.match(runtimeGuard, /value\["schema"\] === HARN_PROVIDER_CATALOG_SCHEMA/)
  assert.throws(
    () => renderProviderCatalogRuntimeGuard({ schema_version: 0, schema: "invalid" }),
    /schema_version must be a positive integer/,
  )

  const strictTextOnlyBase = {
    models: [
      {
        provider: "local",
        id: "measured-text-route",
        tool_support: { native: false, preferred_format: "json", parity: "text_only" },
      },
    ],
  }
  assert.deepEqual(
    findStrictNativeRouteBypasses(strictTextOnlyBase, {
      models: [
        {
          provider: "local",
          id: "measured-text-route",
          tool_support: { native: true, preferred_format: "native", parity: "unknown" },
        },
      ],
    }).map(({ provider, modelId }) => `${provider}/${modelId}`),
    ["local/measured-text-route"],
    "reject an overlay that re-enables native tools on a Harn text-only route",
  )

  assert.deepEqual(
    findStrictNativeRouteBypasses(
      {
        models: [
          {
            provider: "hosted",
            id: "native-unreliable-but-capable",
            tool_support: { native: true, preferred_format: "text", parity: "native_unreliable" },
          },
        ],
      },
      {
        models: [
          {
            provider: "hosted",
            id: "native-unreliable-but-capable",
            tool_support: { native: true, preferred_format: "text", parity: "native_unreliable" },
          },
        ],
      },
    ),
    [],
    "permit an overlay that preserves a Harn native-unreliable route without broadening it",
  )

  assert.deepEqual(
    findStrictNativeRouteBypasses(
      {
        models: [
          {
            provider: "local",
            id: "native-disabled-without-parity",
            tool_support: { native: false, preferred_format: "json" },
          },
        ],
      },
      {
        models: [
          {
            provider: "local",
            id: "native-disabled-without-parity",
            tool_support: { native: false, preferred_format: "native" },
          },
        ],
      },
    ).map(({ provider, modelId }) => `${provider}/${modelId}`),
    ["local/native-disabled-without-parity"],
    "native=false stays authoritative even before a parity sweep is recorded",
  )

  assert.deepEqual(
    findStrictNativeRouteBypasses(strictTextOnlyBase, {
      models: [
        {
          provider: "local",
          id: "measured-text-route",
          tool_support: { native: false, preferred_format: "json", parity: "text_only" },
        },
        {
          provider: "product-private",
          id: "private-native-route",
          tool_support: { native: true, preferred_format: "native" },
        },
      ],
    }),
    [],
    "permit product-private routes and overlays that preserve Harn's strict route",
  )

  assert.deepEqual(
    findStrictNativeRouteBypasses(
      {
        models: [
          {
            provider: "local",
            id: "text-only-alias-route",
            tool_support: { native: false, preferred_format: "json", parity: "text_only" },
          },
        ],
      },
      {
        aliases: [
          {
            name: "unsafe-native-shortcut",
            provider: "local",
            model_id: "text-only-alias-route",
            tool_format: "native",
          },
        ],
      },
    ).map(({ source, alias }) => `${source}:${alias}`),
    ["alias pin:unsafe-native-shortcut"],
    "reject an alias that bypasses Harn's safe format without changing model metadata",
  )

  assert.deepEqual(
    findStrictNativeRouteBypasses(
      {
        models: [
          {
            provider: "hosted",
            id: "contradictory-native-unreliable-route",
            tool_support: { native: true, preferred_format: "native", parity: "native_unreliable" },
          },
        ],
        aliases: [],
      },
      {
        models: [],
        aliases: [
          {
            name: "unsafe-native-shortcut",
            provider: "hosted",
            model_id: "contradictory-native-unreliable-route",
            tool_format: "native",
          },
        ],
      },
    ).map(({ source, alias }) => `${source}:${alias}`),
    ["alias pin:unsafe-native-shortcut"],
    "native_unreliable stays strict even when stale Harn metadata says native",
  )

  assert.throws(
    () => parseCatalogForRouteSafetyComparison({}, "Harn base"),
    /Harn base\.models must be a non-empty array/,
    "an empty Harn base must fail closed instead of erasing every strict route",
  )

  assert.throws(
    () =>
      parseCatalogForRouteSafetyComparison(
        {
          models: [
            { provider: "local", id: "duplicate" },
            { provider: "local", id: "duplicate" },
          ],
        },
        "Harn base",
      ),
    /Harn base\.models contains duplicate route local\/duplicate/,
    "route comparison rejects ambiguous model identity",
  )

  assert.throws(
    () =>
      parseCatalogForRouteSafetyComparison(
        {
          models: [{ provider: "hosted", id: "current-model" }],
          aliases: [
            {
              name: "stale-model",
              provider: "hosted",
              model_id: "removed-model",
            },
          ],
        },
        "product overlay",
      ),
    /product overlay\.aliases contains dangling route stale-model -> hosted\/removed-model/,
    "merged catalog validation rejects aliases whose provider/model route disappeared upstream",
  )

  // THE SAME DEFECT ONE STEP EARLIER. A dangling route is what an alias on a
  // retired model becomes once the baseline drops the row, and the row carries
  // its announced sunset for weeks before that. Refusing on the sunset names
  // the alias while the catalog can still say what replaced it.
  const withSunset = (sunset: string) => ({
    models: [
      { provider: "hosted", id: "preview-model", deprecation: { status: "deprecated", sunset_date: sunset } },
    ],
    aliases: [{ name: "preview", provider: "hosted", model_id: "preview-model" }],
  })
  assert.throws(
    () => parseCatalogForRouteSafetyComparison(withSunset("2020-01-01"), "product overlay"),
    /aliases names preview -> hosted\/preview-model, whose announced sunset 2020-01-01 has passed/,
    "an alias on a route past its announced sunset is refused",
  )
  // A route may be deprecated and still served, which is why the catalog keeps
  // retired rows: model identity is part of the eval pairing key. Only a
  // sunset that has PASSED refuses.
  assert.deepEqual(
    parseCatalogForRouteSafetyComparison(withSunset("2999-01-01"), "product overlay").aliases?.map(
      (alias) => alias.name,
    ),
    ["preview"],
    "an announced sunset still in the future does not refuse the alias",
  )
  assert.deepEqual(
    parseCatalogForRouteSafetyComparison(
      {
        models: [
          { provider: "hosted", id: "retired-but-served", deprecation: { status: "deprecated" } },
        ],
        aliases: [{ name: "kept", provider: "hosted", model_id: "retired-but-served" }],
      },
      "product overlay",
    ).aliases?.map((alias) => alias.name),
    ["kept"],
    "a deprecated route with no announced sunset keeps its alias",
  )
  // UNREADABLE IS NOT CURRENT. A date this cannot parse would otherwise read
  // as a route with no sunset at all, which is the permissive answer.
  assert.throws(
    () => parseCatalogForRouteSafetyComparison(withSunset("27th of August"), "product overlay"),
    /deprecation\.sunset_date is not a YYYY-MM-DD date/,
    "an unparseable sunset is a malformed catalog, not an absent one",
  )
  assert.equal(sunsetHasPassed("2020-01-01", new Date("2020-01-01T12:00:00Z")), false)
  assert.equal(sunsetHasPassed("2020-01-01", new Date("2020-01-02T00:00:01Z")), true)
  assert.equal(sunsetHasPassed("2020-1-1", new Date("2026-01-01T00:00:00Z")), "unreadable")


  // The catalog override gate. Harn's generated catalog is authoritative, so a
  // product overlay that changes a Harn-owned field must be a decision someone
  // made on purpose, recorded with a reason and an owner. bc#6403 is the case
  // that motivated it: a route where the product value was right, the runtime
  // agreed with it, and nothing in the tree said why it existed.
  const harnBase = {
    models: [
      {
        provider: "fireworks",
        id: "gpt-oss-120b",
        tool_support: { native: false, preferred_format: "text", parity: "text_only" },
        format_preferences: { supports_assistant_prefill: true },
      },
      { provider: "hosted", id: "agrees", tool_support: { preferred_format: "native" } },
    ],
  }
  const productOverlay = {
    models: [
      {
        provider: "fireworks",
        id: "gpt-oss-120b",
        tool_support: { native: false, preferred_format: "json", parity: "text_only" },
        format_preferences: { supports_assistant_prefill: true },
      },
      { provider: "hosted", id: "agrees", tool_support: { preferred_format: "native" } },
      // Product-local route Harn does not know: nothing to disagree with.
      { provider: "ollama", id: "local-only", tool_support: { preferred_format: "text" } },
    ],
  }
  const declaration = {
    provider: "fireworks",
    model_id: "gpt-oss-120b",
    field: "tool_support.preferred_format",
    harn: "text",
    burin: "json",
    reason: "measured dispatch fidelity favours json on this route",
    owner: "the lane that observes a regression",
  }

  assert.deepEqual(
    findUndeclaredCatalogDivergences(harnBase, productOverlay, [declaration]),
    [],
    "a divergence declared with a reason and an owner passes, and matching routes stay silent",
  )

  assert.deepEqual(
    findUndeclaredCatalogDivergences(harnBase, productOverlay, []).map((f) => [f.kind, f.field]),
    [["undeclared", "tool_support.preferred_format"]],
    "an undeclared divergence on a Harn-owned field fails",
  )

  // The state that matters most in practice: Harn adopts the product value
  // upstream, the override stops doing anything, and nothing notices.
  assert.deepEqual(
    findUndeclaredCatalogDivergences(productOverlay, productOverlay, [declaration]).map((f) => f.kind),
    ["obsolete"],
    "a declaration whose route no longer diverges fails so the stale override gets deleted",
  )

  // Harn re-measures and moves its own value; the declaration now describes a
  // disagreement that no longer exists in the shape it recorded.
  const harnMoved = JSON.parse(JSON.stringify(harnBase))
  harnMoved.models[0].tool_support.preferred_format = "native"
  assert.deepEqual(
    findUndeclaredCatalogDivergences(harnMoved, productOverlay, [declaration]).map((f) => f.kind),
    ["misdeclared"],
    "a declaration whose recorded Harn value went stale fails instead of silently covering the new gap",
  )

  assert.deepEqual(
    findUndeclaredCatalogDivergences(harnBase, productOverlay, [
      { ...declaration, reason: "  " },
    ]).map((f) => f.detail),
    ["declaration needs a non-empty reason and owner"],
    "a declaration without a reason is not a declaration",
  )

  // Presentation metadata is deliberately out of scope: Burin owns display
  // names and tiers, and guarding them would have meant ~180 declarations for
  // values nobody disputes.
  assert.deepEqual(
    findUndeclaredCatalogDivergences(
      { models: [{ provider: "hosted", id: "m", name: "Harn Name", tier: "frontier" }] },
      { models: [{ provider: "hosted", id: "m", name: "Product Name", tier: "mid" }] },
      [],
    ),
    [],
    "product presentation fields are not Harn-owned and do not need declaring",
  )

  assert.throws(
    () => parseCatalogOverrideDeclarations({ overrides: [{ provider: "p" }] }, "overrides"),
    /overrides\.overrides\[0\]\.model_id must be a non-empty string/,
    "a malformed declaration fails loudly rather than being skipped",
  )

  assert.deepEqual(
    resolveProviderCatalogExportCommand(track(makeFakeHarn({ current: true, legacy: true }))),
    ["provider", "catalog", "export"],
    "prefer the current singular provider catalog command",
  )

  assert.deepEqual(
    resolveProviderCatalogExportCommand(track(makeFakeHarn({ current: true, legacy: false }))),
    ["provider", "catalog", "export"],
    "support Harn versions after the provider command consolidation",
  )

  assert.deepEqual(
    resolveProviderCatalogExportCommand(track(makeFakeHarn({ current: false, legacy: true }))),
    ["providers", "export"],
    "fall back for older bundled Harn pins",
  )

  assert.throws(
    () => resolveProviderCatalogExportCommand(track(makeFakeHarn({ current: false, legacy: false }))),
    /could not find a supported Harn provider catalog export command/,
  )

  console.log("test-generate-model-catalog: all assertions passed")
} finally {
  for (const root of cleanupRoots) {
    fs.rmSync(root, { recursive: true, force: true })
  }
}
