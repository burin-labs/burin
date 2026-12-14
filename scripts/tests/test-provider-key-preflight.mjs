#!/usr/bin/env node

import assert from "node:assert/strict"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { spawnSync } from "node:child_process"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const script = path.join(repoRoot, "scripts", "provider-key-preflight.mjs")
const activeOpenRouterSelector = "google/gemini-3.5-flash-lite"
const activeOpenRouterModel = "google/gemini-3.5-flash-lite"
const fixtureRoot = fs.mkdtempSync(path.join(os.tmpdir(), "burin-provider-preflight-"))
const catalogDirectory = path.join(
  fixtureRoot,
  "Sources",
  "BurinCore",
  "Resources",
  "provider-catalog",
)
fs.mkdirSync(catalogDirectory, { recursive: true })
fs.copyFileSync(
  path.join(repoRoot, "Sources", "BurinCore", "Resources", "provider-catalog", "provider-catalog.json"),
  path.join(catalogDirectory, "provider-catalog.json"),
)

const isolatedEnvironment = {
  ...process.env,
  HOME: fixtureRoot,
  BURIN_EVAL_ENV_FILE: path.join(fixtureRoot, "missing.env"),
}

const projectionPath = path.join(
  fixtureRoot,
  "Sources",
  "BurinCore",
  "Resources",
  "selector-routes.generated.json",
)

// The real projection, so the preflight-versus-resolver comparison runs against
// the artifact the run actually resolves through. Without it that comparison has
// nothing to read and passes over every selector, which reads exactly like
// agreement.
fs.copyFileSync(
  path.join(repoRoot, "Sources", "BurinCore", "Resources", "selector-routes.generated.json"),
  projectionPath,
)

const writeProjection = (routes) =>
  fs.writeFileSync(
    projectionPath,
    JSON.stringify({ schema: "burin.selector_routes.v1", routes }, null, 2),
  )

const restoreProjection = () =>
  fs.copyFileSync(
    path.join(repoRoot, "Sources", "BurinCore", "Resources", "selector-routes.generated.json"),
    projectionPath,
  )

const run = (...args) =>
  spawnSync(process.execPath, [script, "--repo-root", fixtureRoot, ...args], {
    encoding: "utf8",
    env: isolatedEnvironment,
  })

try {
  const catalog = JSON.parse(fs.readFileSync(path.join(catalogDirectory, "provider-catalog.json"), "utf8"))
  const sdkProvider = catalog.providers.find((provider) =>
    provider.auth.required && provider.auth.env.length === 0 && provider.auth.credential_env?.length > 0,
  )
  assert.ok(sdkProvider, "the released catalog must reach an SDK-managed provider")
  const sdkModel = catalog.models.find((model) => model.provider === sdkProvider.id)
  assert.ok(sdkModel, "the SDK-managed provider must have a model route")
  for (const name of sdkProvider.auth.credential_env) delete isolatedEnvironment[name]
  const sdkDeferred = run("--model", `${sdkProvider.id}:${sdkModel.id}`)
  assert.equal(sdkDeferred.status, 0, sdkDeferred.stderr)
  assert.match(sdkDeferred.stderr, /authentication deferred to the provider SDK/)
  assert.doesNotMatch(sdkDeferred.stderr, /requires no provider key|credential.*present/)
  for (const name of sdkProvider.auth.credential_env) {
    isolatedEnvironment[name] = "fixture-sdk-input-must-not-be-printed"
  }
  const sdkInputs = run("--model", `${sdkProvider.id}:${sdkModel.id}`)
  assert.equal(sdkInputs.status, 0, sdkInputs.stderr)
  assert.match(sdkInputs.stderr, /authentication deferred to the provider SDK/)
  assert.doesNotMatch(sdkInputs.stdout + sdkInputs.stderr, /fixture-sdk-input-must-not-be-printed|credential.*present/)
  for (const name of sdkProvider.auth.credential_env) delete isolatedEnvironment[name]

  const mismatch = run("--model", activeOpenRouterSelector, "--provider", "anthropic")
  assert.equal(mismatch.status, 2)
  assert.match(mismatch.stderr, /would dispatch anthropic:/)
  assert.match(mismatch.stderr, /not declared in the bundled provider catalog/)

  isolatedEnvironment.OPENROUTER_API_KEY = "fixture-key-must-not-be-printed"
  const valid = run("--model", activeOpenRouterSelector, "--provider", "openrouter", "--print-resolved")
  assert.equal(valid.status, 0, valid.stderr)
  assert.equal(valid.stdout.trim(), `RESOLVED openrouter ${activeOpenRouterModel}`)
  assert.match(valid.stderr, /OPENROUTER_API_KEY present via process environment/)
  assert.doesNotMatch(valid.stdout + valid.stderr, /fixture-key-must-not-be-printed/)

  const rubric = run("--model", "qwen/qwen3.7-plus", "--provider", "openrouter", "--print-resolved")
  assert.equal(rubric.status, 0, rubric.stderr)
  assert.equal(rubric.stdout.trim(), "RESOLVED openrouter qwen/qwen3.7-plus")
  assert.notEqual(rubric.stdout.trim(), valid.stdout.trim())
  assert.doesNotMatch(rubric.stdout + rubric.stderr, /fixture-key-must-not-be-printed/)

  for (const selector of ["or-gemini-flash", "openrouter/or-gemini-flash"]) {
    const movedAlias = run("--model", selector, "--print-resolved")
    assert.equal(movedAlias.status, 0, movedAlias.stderr)
    assert.equal(movedAlias.stdout.trim(), `RESOLVED openrouter ${activeOpenRouterModel}`)
    assert.doesNotMatch(movedAlias.stdout + movedAlias.stderr, /fixture-key-must-not-be-printed/)
  }

  const catalogRetired = run("--model", "openrouter/google/gemini-2.5-flash")
  assert.equal(catalogRetired.status, 2, catalogRetired.stderr)
  assert.match(catalogRetired.stderr, /status:\s+retired/)
  assert.doesNotMatch(catalogRetired.stdout + catalogRetired.stderr, /fixture-key-must-not-be-printed/)

  // Catalog ids are case-sensitive in the Rust resolver that authors the
  // selector projection. A preflight-only normalization used to approve this
  // differently-cased provider even though the runtime rejects the selector.
  const wrongCaseProvider = run(
    "--model",
    "OpenRouter/anthropic/claude-opus-5",
    "--print-resolved",
  )
  assert.equal(wrongCaseProvider.status, 2, wrongCaseProvider.stderr)
  assert.match(wrongCaseProvider.stderr, /does not resolve to any provider/)
  assert.doesNotMatch(wrongCaseProvider.stdout, /^RESOLVED/m)

  const wrongCaseExplicitProvider = run(
    "--model",
    activeOpenRouterSelector,
    "--provider",
    "OpenRouter",
  )
  assert.equal(wrongCaseExplicitProvider.status, 2, wrongCaseExplicitProvider.stderr)
  assert.match(wrongCaseExplicitProvider.stderr, /provider OpenRouter is not declared/)

  isolatedEnvironment.OPENAI_API_KEY = "fixture-openai-key-must-not-be-printed"
  const slashAlias = run("--model", "openai/mid", "--print-resolved")
  assert.equal(slashAlias.status, 0, slashAlias.stderr)
  assert.match(slashAlias.stdout, /^RESOLVED openai gpt-6.1-sol$/m)
  assert.doesNotMatch(slashAlias.stdout + slashAlias.stderr, /fixture-openai-key-must-not-be-printed/)

  // A whole catalog model id names its serving provider even when the vendor
  // namespace names another provider. A direct-provider key cannot clear it.
  delete isolatedEnvironment.OPENROUTER_API_KEY
  const missingGatewayKey = run("--model", "openai/gpt-5.6-luna")
  assert.equal(missingGatewayKey.status, 1, missingGatewayKey.stderr)
  assert.match(missingGatewayKey.stderr, /resolves to openrouter:openai\/gpt-5\.6-luna, but OPENROUTER_API_KEY is not set/)
  assert.doesNotMatch(missingGatewayKey.stdout, /^RESOLVED/m)

  // DIRECTION CONTROL. The bare selector names one row, so it still resolves to
  // OpenAI direct. A fix that refused every slash-bearing selector, or routed
  // everything through the gateway, would fail here.
  const bare = run("--model", "gpt-5.6-luna", "--print-resolved")
  assert.equal(bare.status, 0, bare.stderr)
  assert.match(bare.stdout, /^RESOLVED openai gpt-5\.6-luna$/m)

  // The vendor need not serve the suffix at all. Check the serving provider's
  // key rather than inventing a provider-native route from that suffix.
  const undeclaredSplit = run("--model", "cohere/north-mini-code:free")
  assert.equal(undeclaredSplit.status, 1, undeclaredSplit.stderr)
  assert.match(undeclaredSplit.stderr, /resolves to openrouter:cohere\/north-mini-code:free, but OPENROUTER_API_KEY is not set/)

  // SECOND DIRECTION CONTROL. An exact slash alias keeps its declared route.
  const unambiguousSlash = run("--model", "openai/mid", "--print-resolved")
  assert.equal(unambiguousSlash.status, 0, unambiguousSlash.stderr)
  assert.match(unambiguousSlash.stdout, /^RESOLVED openai gpt-6.1-sol$/m)

  // An explicit provider-native selector still names the direct route.
  isolatedEnvironment.OPENAI_API_KEY = "fixture-openai-key-must-not-be-printed"
  const named = run("--model", "openai:gpt-5.6-luna", "--provider", "openai", "--print-resolved")
  assert.equal(named.status, 0, named.stderr)
  assert.match(named.stdout, /^RESOLVED openai gpt-5\.6-luna$/m)
  assert.doesNotMatch(named.stdout + named.stderr, /fixture-openai-key-must-not-be-printed/)

  isolatedEnvironment.OPENROUTER_API_KEY = "fixture-key-must-not-be-printed"
  const gatewayWholeId = run("--model", "openai/gpt-5.6-luna", "--print-resolved")
  assert.equal(gatewayWholeId.status, 0, gatewayWholeId.stderr)
  assert.match(gatewayWholeId.stdout, /^RESOLVED openrouter openai\/gpt-5\.6-luna$/m)
  assert.doesNotMatch(gatewayWholeId.stdout + gatewayWholeId.stderr, /fixture-(openai-)?key-must-not-be-printed/)
  const namedOther = run("--model", "openai/gpt-5.6-luna", "--provider", "openrouter", "--print-resolved")
  assert.equal(namedOther.status, 0, namedOther.stderr)
  assert.match(namedOther.stdout, /^RESOLVED openrouter openai\/gpt-5\.6-luna$/m)
  const sameProviderWholeId = run("--model", "openrouter/free", "--print-resolved")
  assert.equal(sameProviderWholeId.status, 0, sameProviderWholeId.stderr)
  assert.match(sameProviderWholeId.stdout, /^RESOLVED openrouter openrouter\/free$/m)
  const wrongProvider = run("--model", "openai/gpt-5.6-luna", "--provider", "openai")
  assert.equal(wrongProvider.status, 2, wrongProvider.stderr)
  assert.match(wrongProvider.stderr, /not declared in the bundled provider catalog/)

  // The preflight and the generated projection must not be able to disagree in
  // silence: a check validating a key for a provider the run will not bill is the
  // whole defect, whichever side is wrong.
  isolatedEnvironment.OPENROUTER_API_KEY = "fixture-key-must-not-be-printed"
  writeProjection([{ selector: activeOpenRouterSelector, provider: "anthropic", modelId: "claude-opus-5", status: "ok" }])
  const drifted = run("--model", activeOpenRouterSelector)
  assert.equal(drifted.status, 2, drifted.stderr)
  assert.match(drifted.stderr, /resolves two different ways/)
  assert.match(drifted.stderr, /selector-routes\.generated\.json/)
  assert.doesNotMatch(drifted.stdout + drifted.stderr, /fixture-key-must-not-be-printed/)

  // A matching provider/model pair is still not a usable route when the
  // resolver projection says it is retired. Credential presence cannot turn a
  // route the run will refuse into a clean preflight.
  writeProjection([
    {
      selector: activeOpenRouterSelector,
      provider: "openrouter",
      modelId: activeOpenRouterModel,
      status: "retired",
      supersededBy: "google/gemini-3-flash-preview",
    },
  ])
  const retired = run("--model", activeOpenRouterSelector)
  assert.equal(retired.status, 2, retired.stderr)
  assert.match(retired.stderr, /status:\s+retired/)
  assert.match(retired.stderr, /superseded by: google\/gemini-3-flash-preview/)
  assert.doesNotMatch(retired.stdout + retired.stderr, /fixture-key-must-not-be-printed/)

  // A projection that cannot be READ is not agreement. Before this, an absent or
  // corrupt generated artifact made the comparison a no-op and the preflight
  // exited 0, which is indistinguishable from the two sides agreeing on every
  // selector. It must refuse and name the artifact instead.
  fs.rmSync(projectionPath)
  const unreadable = run("--model", activeOpenRouterSelector)
  assert.equal(unreadable.status, 2, unreadable.stderr)
  assert.match(unreadable.stderr, /generated selector projection could not be read/)
  assert.match(unreadable.stderr, /selector-routes\.generated\.json/)
  fs.writeFileSync(projectionPath, "{ this is not json")
  const corrupt = run("--model", activeOpenRouterSelector)
  assert.equal(corrupt.status, 2, corrupt.stderr)
  assert.match(corrupt.stderr, /generated selector projection could not be read/)
  fs.writeFileSync(projectionPath, JSON.stringify({ schema: "not.burin.selector-routes.v999", routes: [] }))
  const unsupportedSchema = run("--model", activeOpenRouterSelector)
  assert.equal(unsupportedSchema.status, 2, unsupportedSchema.stderr)
  assert.match(unsupportedSchema.stderr, /unsupported selector routes schema/)
  assert.match(unsupportedSchema.stderr, /burin\.selector_routes\.v1/)
  // A projection with no `routes` array is the same absence wearing a valid-JSON
  // costume, and must not read as a projection that simply listed nothing.
  fs.writeFileSync(projectionPath, JSON.stringify({ schema: "burin.selector_routes.v1" }))
  const shapeless = run("--model", activeOpenRouterSelector)
  assert.equal(shapeless.status, 2, shapeless.stderr)
  assert.match(shapeless.stderr, /generated selector projection could not be read/)

  // A row that is present but half-built is the same absence one level down.
  // `SelectorRoute` declares selector/provider/modelId/status non-optional, so
  // serde refuses such a row on the Rust side; this reader refuses it too. Left
  // accepted, the row reaches this check as `{provider: "", modelId: ""}` and
  // reads as a resolved route to nowhere.
  fs.writeFileSync(
    projectionPath,
    JSON.stringify({
      schema: "burin.selector_routes.v1",
      routes: [{ selector: activeOpenRouterSelector, status: "ok" }],
    }),
  )
  const halfBuilt = run("--model", activeOpenRouterSelector)
  assert.equal(halfBuilt.status, 2, halfBuilt.stderr)
  assert.match(halfBuilt.stderr, /generated selector projection could not be read/)
  assert.match(halfBuilt.stderr, /missing required string `provider`/)
  // Same refusal for a row that is not a record at all.
  fs.writeFileSync(
    projectionPath,
    JSON.stringify({ schema: "burin.selector_routes.v1", routes: [activeOpenRouterSelector] }),
  )
  const notARecord = run("--model", activeOpenRouterSelector)
  assert.equal(notARecord.status, 2, notARecord.stderr)
  assert.match(notARecord.stderr, /is not a route record/)
  // DIRECTION CONTROL: the optional field the generator omits on ordinary rows
  // must stay optional, or this validation would refuse the real artifact.
  writeProjection([
    { selector: activeOpenRouterSelector, provider: "openrouter", modelId: activeOpenRouterModel, status: "ok" },
  ])
  const withoutOptional = run("--model", activeOpenRouterSelector)
  assert.equal(withoutOptional.status, 0, withoutOptional.stderr)

  // A readable projection that omits a selector the CATALOG DECLARES is not an
  // ordinary absence: the generator enumerates every declared selector, so the
  // missing row means the artifact is stale or the resolver refuses a selector
  // this check accepts. Reading a file and finding nothing owed to you is the
  // shape that made the mandatory read satisfiable by an empty routes list.
  writeProjection([{ selector: "something-else-entirely", provider: "openai", modelId: "gpt-5.6-terra", status: "ok" }])
  const stale = run("--model", activeOpenRouterSelector)
  assert.equal(stale.status, 2, stale.stderr)
  assert.ok(stale.stderr.includes(`declares ${activeOpenRouterSelector}`), stale.stderr)
  assert.match(stale.stderr, /owes it a row/)

  // DIRECTION CONTROL for the four refusals above. A projection that READS and
  // does not list a selector it never owed a row is a measured absence, ordinary
  // for the verbatim provider:model spelling the generator deliberately skips,
  // and must still pass. Without this, refusing every absence would look
  // identical to telling the two absences apart.
  const undeclared = run("--model", "openai:gpt-5.6-terra")
  assert.equal(undeclared.status, 0, undeclared.stderr)

  // NON-NULL CONTROL for the comparison above: with the real projection back, the
  // same selector passes. Without this, a comparison that refused everything —
  // or one that read nothing at all — would look identical.
  restoreProjection()
  const agreeing = run("--model", activeOpenRouterSelector)
  assert.equal(agreeing.status, 0, agreeing.stderr)
  assert.match(agreeing.stderr, /OPENROUTER_API_KEY present/)

  console.log("provider key preflight contract: all checks passed")
} finally {
  fs.rmSync(fixtureRoot, { recursive: true, force: true })
}
