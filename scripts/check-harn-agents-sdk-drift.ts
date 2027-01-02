#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Writes the Agents API version that the Mac app and the terminal app send,
// from the OpenAPI document of the pinned Harn. Without `--write` it fails when
// a committed file differs.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { load } from "js-yaml"

import { fetchHarnRepoFile, guardSourceFetch, readPinnedHarnRef } from "./lib/harn-source-fetch.ts"

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
// Harn's canonical OpenAPI document, the one `harn-serve` embeds and packages.
const OPENAPI_SPEC_PATH = "crates/harn-serve/openapi.yaml"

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

if (process.argv.includes("--prefetch")) {
  guardSourceFetch(() => { fetchHarnRepoFile(OPENAPI_SPEC_PATH) })
  process.exit(0)
}

const pinnedRef = readPinnedHarnRef()
let pinnedSpec = ""
guardSourceFetch(() => { pinnedSpec = fetchHarnRepoFile(OPENAPI_SPEC_PATH, pinnedRef) })
projectProtocolVersion(pinnedSpec)
console.log(`check-harn-agents-sdk-drift: OK - the Agents API version matches pinned Harn ${pinnedRef}.`)
