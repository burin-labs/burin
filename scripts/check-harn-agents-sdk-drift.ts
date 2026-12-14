#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails when the editor extension's vendored Agents API SDK no longer matches
// the OpenAPI spec from the pinned Harn source.
//
// The SDK is generated in Harn from `crates/harn-serve/openapi.yaml` and then
// vendored into Burin. Burin should not carry a second copy of that spec; the
// committed SDK manifest records the source spec hash, and this guard compares
// that hash to the same pinned Harn source ref used by the other
// generated-artifact checks.
//
// `--write` regenerates a drifted SDK by running Harn's own generator
// (`scripts/generate_sdk_clients.sh`) at the pinned ref, so a repin produces
// exactly what the Harn side would, byte for byte.

import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { load } from "js-yaml"

import {
  fetchHarnRepoFile,
  guardSourceFetch,
  readPinnedHarnRef,
} from "./lib/harn-source-fetch.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const SDK_DIR = path.join(ROOT_DIR, "editor-extension", "src", "generated", "harn-agents-api")
const MANIFEST_PATH = path.join(SDK_DIR, "harn-sdk-generation.txt")
// Harn's canonical OpenAPI document, the one `harn-serve` embeds and packages.
const OPENAPI_SPEC_PATH = "crates/harn-serve/openapi.yaml"
// Harn before burin-labs/harn#8983 kept a byte-identical copy at this path, and
// its generator read and recorded the copy. Accept that manifest value, and
// stage the canonical document there too so an older pinned generator runs.
const LEGACY_OPENAPI_SPEC_PATH = "spec/openapi.yaml"
// What Harn's generator reads from its own checkout.
const GENERATOR_INPUTS = [OPENAPI_SPEC_PATH, "scripts/generate_sdk_clients.sh", "Cargo.toml"]

type AgentsProtocolSpec = {
  components?: {
    parameters?: { ProtocolVersion?: { schema?: { enum?: unknown } } }
    schemas?: { Discovery?: { properties?: { current_version?: { enum?: unknown } } } }
  }
}

function projectProtocolVersion(text: string): void {
  const spec = load(text) as AgentsProtocolSpec | undefined
  const header = spec?.components?.parameters?.ProtocolVersion?.schema?.enum
  const discovery = spec?.components?.schemas?.Discovery?.properties?.current_version?.enum
  if (!Array.isArray(header) || header.length !== 1 || typeof header[0] !== "string"
    || !/^agents-protocol-\d{4}-\d{2}-\d{2}$/.test(header[0])
    || !Array.isArray(discovery) || discovery.length !== 1 || discovery[0] !== header[0]) {
    fail("pinned Agents API must declare one matching request and discovery protocol version")
  }
  const version = JSON.stringify(header[0])
  const provenance = "// GENERATED from pinned Harn Agents API OpenAPI by scripts/check-harn-agents-sdk-drift.ts.\n"
  const projections = [
    ["editor-extension/src/generated/harn-agents-api/protocol.gen.ts", `${provenance}import type { ProtocolVersion } from "./types.gen"\n\nexport const HARN_AGENTS_PROTOCOL_VERSION: ProtocolVersion = ${version}\n`],
    ["Sources/BurinCore/Harn/HarnAgentsProtocol.generated.swift", `${provenance}public enum HarnAgentsProtocol {\n    public static let version = ${version}\n}\n`],
    ["crates/burin-tui/protocol/src/harn_agents_protocol.generated.rs", `${provenance}pub const AGENTS_PROTOCOL_VERSION: &str = ${version};\n`],
  ]
  for (const [relative, content] of projections) {
    const destination = path.join(ROOT_DIR, relative)
    if (process.argv.includes("--write")) {
      fs.writeFileSync(destination, content)
    } else if (!fs.existsSync(destination) || fs.readFileSync(destination, "utf8") !== content) {
      fail(`${relative} is stale; regenerate with pnpm run codegen:agents-sdk`)
    }
  }
}

function fail(message: string): never {
  console.error(`check-harn-agents-sdk-drift: ${message}`)
  process.exit(1)
}

function parseManifest(text: string): Map<string, string> {
  const fields = new Map<string, string>()
  for (const rawLine of text.split("\n")) {
    const line = rawLine.trim()
    if (line.length === 0 || line.startsWith("#")) {
      continue
    }
    const separator = line.indexOf("=")
    if (separator <= 0) {
      fail(`malformed manifest line in ${MANIFEST_PATH}: ${rawLine}`)
    }
    fields.set(line.slice(0, separator), line.slice(separator + 1))
  }
  return fields
}

function requiredField(fields: Map<string, string>, name: string): string {
  const value = fields.get(name)
  if (value === undefined || value.length === 0) {
    fail(`missing required manifest field ${name} in ${MANIFEST_PATH}`)
  }
  return value
}

function sha256Hex(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex")
}

if (process.argv.includes("--prefetch")) {
  guardSourceFetch(() => { fetchHarnRepoFile(OPENAPI_SPEC_PATH) })
  process.exit(0)
}

const manifest = parseManifest(fs.readFileSync(MANIFEST_PATH, "utf8"))
const manifestSpec = requiredField(manifest, "openapi_spec")
if (manifestSpec !== OPENAPI_SPEC_PATH && manifestSpec !== LEGACY_OPENAPI_SPEC_PATH) {
  fail(`manifest openapi_spec=${manifestSpec}; expected ${OPENAPI_SPEC_PATH}`)
}

const committedHash = requiredField(manifest, "openapi_sha256")
if (!/^[0-9a-f]{64}$/.test(committedHash)) {
  fail(`manifest openapi_sha256 must be one lowercase SHA-256 hex digest; got ${committedHash}`)
}

const pinnedRef = readPinnedHarnRef()
let expectedHash = ""
let pinnedSpec = ""
guardSourceFetch(() => {
  pinnedSpec = fetchHarnRepoFile(OPENAPI_SPEC_PATH, pinnedRef)
  expectedHash = sha256Hex(pinnedSpec)
})
if (committedHash !== expectedHash && process.argv.includes("--write")) {
  regenerate(pinnedRef)
  projectProtocolVersion(pinnedSpec)
  console.log(`check-harn-agents-sdk-drift: regenerated the Agents API SDK from pinned Harn ${pinnedRef}.`)
  process.exit(0)
}

projectProtocolVersion(pinnedSpec)
if (committedHash !== expectedHash) {
  const manifestVersion = manifest.get("harn_version") ?? "<missing>"
  fail(
    `vendored Agents API SDK was generated from ${manifestSpec} hash ${committedHash}, ` +
      `but pinned Harn ${pinnedRef} has ${expectedHash}.\n` +
      `  Manifest harn_version=${manifestVersion}.\n` +
      "  Regenerate with `pnpm run codegen:agents-sdk` (a repin runs it).",
  )
}

function regenerate(ref: string): void {
  const harnRoot = fs.mkdtempSync(path.join(os.tmpdir(), "harn-agents-sdk-"))
  try {
    guardSourceFetch(() => {
      for (const input of GENERATOR_INPUTS) {
        fs.mkdirSync(path.join(harnRoot, path.dirname(input)), { recursive: true })
        fs.writeFileSync(path.join(harnRoot, input), fetchHarnRepoFile(input, ref))
      }
      fs.mkdirSync(path.join(harnRoot, path.dirname(LEGACY_OPENAPI_SPEC_PATH)), { recursive: true })
      fs.copyFileSync(path.join(harnRoot, OPENAPI_SPEC_PATH), path.join(harnRoot, LEGACY_OPENAPI_SPEC_PATH))
    })
    const output = path.join(harnRoot, "out")
    execFileSync("bash", [path.join(harnRoot, "scripts/generate_sdk_clients.sh"), "--language", "typescript", "--output-dir", output], {
      cwd: harnRoot,
      stdio: ["ignore", "ignore", "inherit"],
    })
    fs.rmSync(SDK_DIR, { recursive: true, force: true })
    fs.cpSync(path.join(output, "typescript"), SDK_DIR, { recursive: true })
  } finally {
    fs.rmSync(harnRoot, { recursive: true, force: true })
  }
}

console.log(
  `check-harn-agents-sdk-drift: OK - editor-extension Agents API SDK manifest matches pinned Harn ${pinnedRef}.`,
)
