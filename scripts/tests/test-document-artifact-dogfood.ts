import { existsSync, readFileSync, rmSync, statSync } from "node:fs"
import { join } from "node:path"
import { spawnSync } from "node:child_process"
import { tmpdir } from "node:os"
import {
  ARTIFACT_MANIFEST_KIND,
  ARTIFACT_MANIFEST_MIME_TYPE,
  ARTIFACT_SCHEMA_VERSION,
  DOCUMENT_ARTIFACT_CONTRACT_PACKAGE,
  DOCUMENT_ARTIFACT_CONTRACT_VERSION,
  DOCUMENT_ARTIFACT_MANIFEST_KEYS,
  DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH,
  DOCUMENT_FILE_ARTIFACT_KEYS,
  hasExactKeys,
} from "../document-artifact-contract.ts"

const repoRoot = process.cwd()
const out = join(tmpdir(), "burin-document-artifact-dogfood-test")
rmSync(out, { recursive: true, force: true })

const child = spawnSync(
  process.execPath,
  [
    "--experimental-strip-types",
    "--no-warnings",
    "scripts/dogfood-document-artifacts.ts",
    "--offline",
    "--skip-headless-preflight",
    "--out",
    out,
    "--print-json",
  ],
  { cwd: repoRoot, encoding: "utf8" },
)

if (child.status !== 0) {
  console.error(child.stdout)
  console.error(child.stderr)
  process.exit(child.status ?? 1)
}

const result = JSON.parse(child.stdout)
if (result.ok !== true) {
  throw new Error(`dogfood result was not ok: ${child.stdout}`)
}
if (result.headless_preflight !== "skipped") {
  throw new Error(`expected skipped preflight in offline test, got ${result.headless_preflight}`)
}
if (result.headless_agent_probe !== "skipped") {
  throw new Error(`expected skipped agent probe in offline test, got ${result.headless_agent_probe}`)
}

const pdf = join(out, "artifacts", "dogfood-report.pdf")
const png = join(out, "artifacts", "dogfood-chart.png")
const manifest = join(out, "artifacts", "manifest.json")
const updates = join(out, "artifacts", "session-updates.ndjson")

for (const path of [pdf, png, manifest, updates]) {
  if (!existsSync(path)) {
    throw new Error(`missing expected dogfood file: ${path}`)
  }
  if (statSync(path).size <= 0) {
    throw new Error(`empty expected dogfood file: ${path}`)
  }
}

const pdfBytes = readFileSync(pdf)
if (pdfBytes.subarray(0, 5).toString("ascii") !== "%PDF-") {
  throw new Error("PDF header is invalid")
}
if (!pdfBytes.includes(Buffer.from("Burin/Harn Document Artifact Dogfood"))) {
  throw new Error("PDF title text is missing")
}

const pngBytes = readFileSync(png)
const pngSignature = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
if (!pngBytes.subarray(0, 8).equals(pngSignature)) {
  throw new Error("PNG signature is invalid")
}

const manifestJson = JSON.parse(readFileSync(manifest, "utf8"))
assertExactKeys("manifest", manifestJson, DOCUMENT_ARTIFACT_MANIFEST_KEYS)
if (manifestJson.schema_version !== ARTIFACT_SCHEMA_VERSION) {
  throw new Error(`manifest schema version is not canonical: ${JSON.stringify(manifestJson)}`)
}
if (manifestJson.kind !== ARTIFACT_MANIFEST_KIND) {
  throw new Error(`manifest kind is not artifact_manifest: ${JSON.stringify(manifestJson)}`)
}
if (manifestJson.metadata?.contract_package !== DOCUMENT_ARTIFACT_CONTRACT_PACKAGE) {
  throw new Error(`manifest contract package is not canonical: ${JSON.stringify(manifestJson)}`)
}
if (manifestJson.metadata?.contract_version !== DOCUMENT_ARTIFACT_CONTRACT_VERSION) {
  throw new Error(`manifest contract version is not current: ${JSON.stringify(manifestJson)}`)
}
if (manifestJson.artifact_count !== 2) {
  throw new Error(`manifest artifact_count should be 2: ${JSON.stringify(manifestJson)}`)
}
if (!Array.isArray(manifestJson.artifacts) || manifestJson.artifacts.length !== 2) {
  throw new Error("manifest should contain two artifacts")
}
let totalSize = 0
for (const artifact of manifestJson.artifacts) {
  assertExactKeys(`artifact ${artifact.name}`, artifact, DOCUMENT_FILE_ARTIFACT_KEYS)
  if (typeof artifact.uri !== "string" || !artifact.uri.startsWith("file://")) {
    throw new Error(`artifact uri is not a file URI: ${JSON.stringify(artifact)}`)
  }
  if (typeof artifact.sha256 !== "string" || !/^sha256:[a-f0-9]{64}$/.test(artifact.sha256)) {
    throw new Error(`artifact sha256 is invalid: ${JSON.stringify(artifact)}`)
  }
  if (typeof artifact.size_bytes !== "number" || artifact.size_bytes <= 0) {
    throw new Error(`artifact size_bytes is invalid: ${JSON.stringify(artifact)}`)
  }
  totalSize += artifact.size_bytes
}
if (manifestJson.total_size_bytes !== totalSize) {
  throw new Error(`manifest total_size_bytes does not match artifacts: ${JSON.stringify(manifestJson)}`)
}

const updateLines = readFileSync(updates, "utf8").trim().split("\n")
if (updateLines.length !== 3) {
  throw new Error("expected one manifest ACP artifact update and two file artifact update lines")
}
const manifestUpdate = JSON.parse(updateLines[0])
const manifestHarn = manifestUpdate._meta?.harn
if (manifestUpdate.sessionUpdate !== "artifact") {
  throw new Error(`invalid manifest artifact update: ${updateLines[0]}`)
}
if (!manifestHarn || manifestHarn.kind !== ARTIFACT_MANIFEST_KIND) {
  throw new Error(`manifest artifact update is missing _meta.harn metadata: ${updateLines[0]}`)
}
if (
  typeof manifestHarn.artifactId !== "string" ||
  !manifestHarn.artifactId.startsWith("artifact-manifest-")
) {
  throw new Error(`manifest artifact update has invalid artifactId: ${updateLines[0]}`)
}
if (manifestHarn.mimeType !== ARTIFACT_MANIFEST_MIME_TYPE) {
  throw new Error(`manifest artifact update has invalid MIME type: ${updateLines[0]}`)
}
if (manifestHarn.sizeBytes !== statSync(manifest).size) {
  throw new Error(`manifest artifact update has invalid sizeBytes: ${updateLines[0]}`)
}
if (JSON.stringify(manifestHarn.spec) !== JSON.stringify(manifestJson)) {
  throw new Error(`manifest artifact update spec does not match manifest: ${updateLines[0]}`)
}
if (
  manifestHarn.fallback !==
  "Burin/Harn document artifact dogfood: dogfood-report.pdf, dogfood-chart.png"
) {
  throw new Error(`manifest artifact update fallback is invalid: ${updateLines[0]}`)
}
if (manifestHarn.metadata?.contract_package !== DOCUMENT_ARTIFACT_CONTRACT_PACKAGE) {
  throw new Error(`manifest artifact update contract package is not current: ${updateLines[0]}`)
}
if (manifestHarn.metadata?.contract_version !== DOCUMENT_ARTIFACT_CONTRACT_VERSION) {
  throw new Error(`manifest artifact update contract version is not current: ${updateLines[0]}`)
}

for (let index = 1; index < updateLines.length; index += 1) {
  const line = updateLines[index]
  const update = JSON.parse(line)
  const artifact = manifestJson.artifacts[index - 1]
  if (update.sessionUpdate !== "artifact") {
    throw new Error(`invalid artifact update: ${line}`)
  }
  const harn = update._meta?.harn
  if (!harn || harn.kind !== "file") {
    throw new Error(`artifact update is missing _meta.harn file metadata: ${line}`)
  }
  if (typeof harn.artifactId !== "string" || !harn.artifactId.startsWith("file-")) {
    throw new Error(`artifact update has invalid artifactId: ${line}`)
  }
  if (harn.mimeType !== artifact.mime_type || harn.sizeBytes !== artifact.size_bytes) {
    throw new Error(`artifact update does not mirror manifest metadata: ${line}`)
  }
  if (JSON.stringify(harn.spec) !== JSON.stringify(artifact)) {
    throw new Error(`artifact update spec does not match manifest artifact: ${line}`)
  }
  if (harn.provenance?.manifest !== DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH) {
    throw new Error(`artifact update does not point back to the manifest: ${line}`)
  }
  if (harn.metadata?.contract_package !== DOCUMENT_ARTIFACT_CONTRACT_PACKAGE) {
    throw new Error(`artifact update contract package is not current: ${line}`)
  }
  if (harn.metadata?.contract_version !== DOCUMENT_ARTIFACT_CONTRACT_VERSION) {
    throw new Error(`artifact update contract version is not current: ${line}`)
  }
}

console.log("document artifact dogfood test passed")

function assertExactKeys(label: string, value: unknown, expected: string[]): void {
  if (!hasExactKeys(value, expected)) {
    const actual = value && typeof value === "object" && !Array.isArray(value) ? Object.keys(value).sort() : []
    const canonical = [...expected].sort()
    throw new Error(`${label} keys drifted: expected ${canonical.join(", ")}, got ${actual.join(", ")}`)
  }
}
