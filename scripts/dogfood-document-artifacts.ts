#!/usr/bin/env node

import { createHash } from "node:crypto"
import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { deflateSync } from "node:zlib"
import { spawnSync } from "node:child_process"
import https from "node:https"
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
} from "./document-artifact-contract.ts"

type FileArtifactSpec = {
  name: string
  relative_path: string
  uri: string
  mime_type: string
  size_bytes: number
  sha256: string
}

type ArtifactManifest = {
  schema_version: typeof ARTIFACT_SCHEMA_VERSION
  kind: typeof ARTIFACT_MANIFEST_KIND
  title: string
  artifact_count: number
  total_size_bytes: number
  artifacts: FileArtifactSpec[]
  metadata: {
    generator: string
    contract_package: typeof DOCUMENT_ARTIFACT_CONTRACT_PACKAGE
    contract_version: typeof DOCUMENT_ARTIFACT_CONTRACT_VERSION
  }
}

type ArtifactSessionUpdate = {
  sessionUpdate: "artifact"
  _meta: {
    harn: {
      artifactId: string
      kind: "artifact_manifest" | "file"
      title: string
      mimeType: string
      spec: ArtifactManifest | FileArtifactSpec
      fallback?: string
      sizeBytes: number
      provenance: {
        generator: string
        manifest?: string
      }
      metadata: Record<string, string>
    }
  }
}

type DogfoodResult = {
  ok: boolean
  output_dir: string
  used_openai: boolean
  headless_preflight: "passed" | "failed" | "skipped"
  headless_agent_probe: "passed" | "failed" | "skipped"
  manifest: ArtifactManifest
  checks: Record<string, boolean | string>
}

type Options = {
  out: string
  offline: boolean
  useOpenAI: boolean
  requireOpenAI: boolean
  skipHeadlessPreflight: boolean
  runHeadlessAgent: boolean
  model: string
  headlessBin: string
  printJson: boolean
}

const repoRoot = resolve(dirname(new URL(import.meta.url).pathname), "..")
const DOGFOOD_GENERATOR = "scripts/dogfood-document-artifacts.ts"

function parseArgs(argv: string[]): Options {
  const options: Options = {
    out: join(repoRoot, ".burin", "document-artifact-dogfood"),
    offline: false,
    useOpenAI: false,
    requireOpenAI: false,
    skipHeadlessPreflight: false,
    runHeadlessAgent: false,
    model: "gpt4o-mini",
    headlessBin: "",
    printJson: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === "--out") {
      options.out = resolve(requiredValue(argv, i))
      i += 1
    } else if (arg === "--offline") {
      options.offline = true
    } else if (arg === "--use-openai") {
      options.useOpenAI = true
    } else if (arg === "--require-openai") {
      options.useOpenAI = true
      options.requireOpenAI = true
    } else if (arg === "--skip-headless-preflight") {
      options.skipHeadlessPreflight = true
    } else if (arg === "--run-headless-agent") {
      options.runHeadlessAgent = true
    } else if (arg === "--model") {
      options.model = requiredValue(argv, i)
      i += 1
    } else if (arg === "--headless-bin") {
      options.headlessBin = resolve(requiredValue(argv, i))
      i += 1
    } else if (arg === "--print-json") {
      options.printJson = true
    } else if (arg === "--help" || arg === "-h") {
      printHelp()
      process.exit(0)
    } else {
      throw new Error(`unknown argument: ${arg}`)
    }
  }
  if (options.offline && options.requireOpenAI) {
    throw new Error("--offline conflicts with --require-openai")
  }
  return options
}

function requiredValue(argv: string[], index: number): string {
  const value = argv[index + 1]
  if (!value || value.startsWith("--")) {
    throw new Error(`${argv[index]} requires a value`)
  }
  return value
}

function printHelp(): void {
  console.log(`Usage: node --experimental-strip-types scripts/dogfood-document-artifacts.ts [options]

Generate and verify a real PDF/PNG artifact bundle for Burin/Harn dogfooding.

Options:
  --out <dir>                  Output directory (default: .burin/document-artifact-dogfood)
  --offline                    Do not make cloud model calls
  --use-openai                 Use OPENAI_API_KEY from .env/process for report wording
  --require-openai             Fail if the OpenAI call cannot complete
  --skip-headless-preflight    Do not run burin headless preflight
  --run-headless-agent         Ask burin headless agent to inspect the manifest
  --headless-bin <path>        burin headless binary path
  --model <alias>              Headless model alias (default: gpt4o-mini)
  --print-json                 Print compact JSON
`)
}

function loadDotenv(path: string): Record<string, string> {
  if (!existsSync(path)) {
    return {}
  }
  const env: Record<string, string> = {}
  for (const rawLine of readFileSync(path, "utf8").split(/\r?\n/)) {
    const line = rawLine.trim()
    if (!line || line.startsWith("#")) {
      continue
    }
    const eq = line.indexOf("=")
    if (eq <= 0) {
      continue
    }
    const key = line.slice(0, eq).trim()
    let value = line.slice(eq + 1).trim()
    if (
      (value.startsWith("\"") && value.endsWith("\"")) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1)
    }
    env[key] = value
  }
  return env
}

async function openAIReportSummary(env: Record<string, string>, requireOpenAI: boolean): Promise<string> {
  const apiKey = env.OPENAI_API_KEY || process.env.OPENAI_API_KEY
  if (!apiKey) {
    if (requireOpenAI) {
      throw new Error("OPENAI_API_KEY is not set")
    }
    return fallbackSummary()
  }
  const body = JSON.stringify({
    model: "gpt-5.4-mini",
    messages: [
      {
        role: "system",
        content: "Return one concise paragraph for a PDF dogfood report. No markdown.",
      },
      {
        role: "user",
        content:
          "Summarize why deterministic file artifact generation and verification matters for Burin/Harn agents.",
      },
    ],
    max_tokens: 120,
    temperature: 0.2,
  })
  try {
    const response = await httpsJson("api.openai.com", "/v1/chat/completions", apiKey, body)
    const choices = Array.isArray(response.choices) ? response.choices : []
    const first = choices[0]
    const content = first?.message?.content
    if (typeof content === "string" && content.trim()) {
      return content.trim()
    }
    if (requireOpenAI) {
      throw new Error("OpenAI response did not contain message content")
    }
    return fallbackSummary()
  } catch (error) {
    if (requireOpenAI) {
      throw error
    }
    return fallbackSummary()
  }
}

function httpsJson(
  host: string,
  path: string,
  apiKey: string,
  body: string,
): Promise<Record<string, unknown>> {
  return new Promise((resolvePromise, rejectPromise) => {
    const request = https.request(
      {
        host,
        path,
        method: "POST",
        headers: {
          Authorization: `Bearer ${apiKey}`,
          "Content-Type": "application/json",
          "Content-Length": Buffer.byteLength(body).toString(),
        },
      },
      response => {
        const chunks: Buffer[] = []
        response.on("data", chunk => {
          if (Buffer.isBuffer(chunk)) {
            chunks.push(chunk)
          } else {
            chunks.push(Buffer.from(chunk))
          }
        })
        response.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8")
          if ((response.statusCode ?? 500) < 200 || (response.statusCode ?? 500) >= 300) {
            rejectPromise(new Error(`OpenAI HTTP ${response.statusCode}: ${redact(text)}`))
            return
          }
          try {
            resolvePromise(JSON.parse(text) as Record<string, unknown>)
          } catch (error) {
            rejectPromise(error)
          }
        })
      },
    )
    request.on("error", rejectPromise)
    request.write(body)
    request.end()
  })
}

function fallbackSummary(): string {
  return [
    "This dogfood report proves that Burin and Harn can create durable document",
    "artifacts as files, verify their binary formats, and carry metadata without",
    "embedding raw PDF or image bytes in transcripts.",
  ].join(" ")
}

function redact(text: string | undefined): string {
  return (text ?? "").replace(/[A-Za-z0-9_-]{20,}/g, "<redacted>")
}

function crc32(buffer: Buffer): number {
  let crc = 0xffffffff
  for (const byte of buffer) {
    crc ^= byte
    for (let bit = 0; bit < 8; bit += 1) {
      crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0)
    }
  }
  return (crc ^ 0xffffffff) >>> 0
}

function pngChunk(type: string, data: Buffer): Buffer {
  const typeBuffer = Buffer.from(type, "ascii")
  const length = Buffer.alloc(4)
  length.writeUInt32BE(data.length, 0)
  const crc = Buffer.alloc(4)
  crc.writeUInt32BE(crc32(Buffer.concat([typeBuffer, data])), 0)
  return Buffer.concat([length, typeBuffer, data, crc])
}

function createPngChart(path: string): void {
  const width = 640
  const height = 360
  const pixels = Buffer.alloc((width * 3 + 1) * height)
  const bars = [
    { x: 90, y: 80, w: 90, h: 220, color: [41, 128, 185] },
    { x: 240, y: 130, w: 90, h: 170, color: [39, 174, 96] },
    { x: 390, y: 105, w: 90, h: 195, color: [192, 57, 43] },
  ]
  for (let y = 0; y < height; y += 1) {
    const rowStart = y * (width * 3 + 1)
    pixels[rowStart] = 0
    for (let x = 0; x < width; x += 1) {
      let color = [248, 249, 250]
      if (x >= 60 && x <= 540 && y >= 300 && y <= 304) {
        color = [52, 73, 94]
      }
      for (const bar of bars) {
        if (x >= bar.x && x < bar.x + bar.w && y >= bar.y && y < bar.y + bar.h) {
          color = bar.color
        }
      }
      const offset = rowStart + 1 + x * 3
      pixels[offset] = color[0]
      pixels[offset + 1] = color[1]
      pixels[offset + 2] = color[2]
    }
  }
  const ihdr = Buffer.alloc(13)
  ihdr.writeUInt32BE(width, 0)
  ihdr.writeUInt32BE(height, 4)
  ihdr[8] = 8
  ihdr[9] = 2
  ihdr[10] = 0
  ihdr[11] = 0
  ihdr[12] = 0
  writeFileSync(
    path,
    Buffer.concat([
      Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
      pngChunk("IHDR", ihdr),
      pngChunk("IDAT", deflateSync(pixels)),
      pngChunk("IEND", Buffer.alloc(0)),
    ]),
  )
}

function pdfTextLine(x: number, y: number, size: number, text: string): string {
  return `BT /F1 ${size} Tf ${x} ${y} Td (${escapePdfText(text)}) Tj ET\n`
}

function escapePdfText(text: string): string {
  return text.replace(/\\/g, "\\\\").replace(/\(/g, "\\(").replace(/\)/g, "\\)")
}

function createPdfReport(path: string, summary: string): void {
  const lines: string[] = []
  let y = 750
  const add = (x: number, size: number, text: string, gap = 18): void => {
    lines.push(pdfTextLine(x, y, size, text))
    y -= gap
  }
  const row = (left: string, middle: string, right: string): void => {
    lines.push(pdfTextLine(72, y, 10, left))
    lines.push(pdfTextLine(220, y, 10, middle))
    lines.push(pdfTextLine(410, y, 10, right))
    y -= 22
  }
  add(72, 18, "Burin/Harn Document Artifact Dogfood", 30)
  add(72, 10, `Generated by ${DOGFOOD_GENERATOR}`, 45)
  add(72, 13, "Summary", 25)
  for (const line of clippedLines(wrap(summary, 78), 8)) {
    add(72, 10, line, 15)
  }
  y -= 20
  add(72, 13, "Artifact Contract", 25)
  row("Name", "MIME type", "Verification")
  row("dogfood-report.pdf", "application/pdf", "pdfinfo + hash")
  row("dogfood-chart.png", "image/png", "PNG signature + hash")
  y -= 16
  add(72, 13, "Findings", 28)
  add(72, 10, "1. Binary payloads stay on disk; transcripts carry file references.", 22)
  add(72, 10, "2. Manifest metadata records MIME type, byte size, and SHA-256.", 22)
  add(72, 10, "3. Companion chart file: artifacts/dogfood-chart.png.", 22)
  const content = lines.join("")
  const objects = [
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    `<< /Length ${Buffer.byteLength(content, "utf8")} >>\nstream\n${content}endstream`,
  ]
  writeFileSync(path, buildPdf(objects))
}

function wrap(text: string, width: number): string[] {
  const words = text.split(/\s+/)
  const lines: string[] = []
  let current = ""
  for (const word of words) {
    const next = current ? `${current} ${word}` : word
    if (next.length > width && current) {
      lines.push(current)
      current = word
    } else {
      current = next
    }
  }
  if (current) {
    lines.push(current)
  }
  return lines
}

function clippedLines(lines: string[], maxLines: number): string[] {
  if (lines.length <= maxLines) {
    return lines
  }
  const clipped = lines.slice(0, maxLines)
  clipped[maxLines - 1] = `${clipped[maxLines - 1].replace(/\.*$/, "")}...`
  return clipped
}

function buildPdf(objects: string[]): Buffer {
  const chunks: Buffer[] = [Buffer.from("%PDF-1.4\n", "utf8")]
  const offsets = [0]
  for (let index = 0; index < objects.length; index += 1) {
    offsets.push(Buffer.concat(chunks).length)
    chunks.push(Buffer.from(`${index + 1} 0 obj\n${objects[index]}\nendobj\n`, "utf8"))
  }
  const xrefOffset = Buffer.concat(chunks).length
  const xref = [
    "xref",
    `0 ${objects.length + 1}`,
    "0000000000 65535 f ",
    ...offsets.slice(1).map(offset => `${offset.toString().padStart(10, "0")} 00000 n `),
    "trailer",
    `<< /Size ${objects.length + 1} /Root 1 0 R >>`,
    "startxref",
    xrefOffset.toString(),
    "%%EOF",
    "",
  ].join("\n")
  chunks.push(Buffer.from(xref, "utf8"))
  return Buffer.concat(chunks)
}

function sha256(path: string): string {
  return createHash("sha256").update(readFileSync(path)).digest("hex")
}

function sha256Hex(text: string): string {
  return createHash("sha256").update(text).digest("hex")
}

function fileUri(path: string): string {
  return `file://${resolve(path)}`
}

function artifactId(artifact: FileArtifactSpec): string {
  return `file-${sha256Hex(`${artifact.uri}\n${artifact.sha256}\n${artifact.mime_type}`)}`
}

function createArtifactSpecs(root: string): FileArtifactSpec[] {
  const entries = [
    { name: "dogfood-report.pdf", relative_path: "artifacts/dogfood-report.pdf", mime_type: "application/pdf" },
    { name: "dogfood-chart.png", relative_path: "artifacts/dogfood-chart.png", mime_type: "image/png" },
  ]
  return entries.map(entry => {
    const path = join(root, entry.relative_path)
    return {
      ...entry,
      uri: fileUri(path),
      size_bytes: statSync(path).size,
      sha256: `sha256:${sha256(path)}`,
    }
  })
}

function createManifest(artifacts: FileArtifactSpec[]): ArtifactManifest {
  return {
    schema_version: ARTIFACT_SCHEMA_VERSION,
    kind: ARTIFACT_MANIFEST_KIND,
    title: "Burin/Harn document artifact dogfood",
    artifact_count: artifacts.length,
    total_size_bytes: artifacts.reduce((total, artifact) => total + artifact.size_bytes, 0),
    artifacts,
    metadata: {
      generator: DOGFOOD_GENERATOR,
      contract_package: DOCUMENT_ARTIFACT_CONTRACT_PACKAGE,
      contract_version: DOCUMENT_ARTIFACT_CONTRACT_VERSION,
    },
  }
}

function artifactManifestId(manifest: ArtifactManifest): string {
  return `artifact-manifest-${sha256Hex(JSON.stringify(manifest))}`
}

function artifactManifestFallback(manifest: ArtifactManifest): string {
  return `${manifest.title}: ${manifest.artifacts.map(artifact => artifact.name).join(", ")}`
}

function createArtifactManifestUpdate(
  manifest: ArtifactManifest,
  manifestSizeBytes: number,
): ArtifactSessionUpdate {
  return {
    sessionUpdate: "artifact",
    _meta: {
      harn: {
        artifactId: artifactManifestId(manifest),
        kind: ARTIFACT_MANIFEST_KIND,
        title: manifest.title,
        mimeType: ARTIFACT_MANIFEST_MIME_TYPE,
        spec: manifest,
        fallback: artifactManifestFallback(manifest),
        sizeBytes: manifestSizeBytes,
        provenance: {
          generator: DOGFOOD_GENERATOR,
        },
        metadata: {
          relative_path: DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH,
          contract_package: DOCUMENT_ARTIFACT_CONTRACT_PACKAGE,
          contract_version: DOCUMENT_ARTIFACT_CONTRACT_VERSION,
        },
      },
    },
  }
}

function createArtifactUpdate(artifact: FileArtifactSpec): ArtifactSessionUpdate {
  return {
    sessionUpdate: "artifact",
    _meta: {
      harn: {
        artifactId: artifactId(artifact),
        kind: "file",
        title: artifact.name,
        mimeType: artifact.mime_type,
        spec: artifact,
        sizeBytes: artifact.size_bytes,
        provenance: {
          generator: DOGFOOD_GENERATOR,
          manifest: DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH,
        },
        metadata: {
          relative_path: artifact.relative_path,
          contract_package: DOCUMENT_ARTIFACT_CONTRACT_PACKAGE,
          contract_version: DOCUMENT_ARTIFACT_CONTRACT_VERSION,
        },
      },
    },
  }
}

function writeArtifactUpdates(
  path: string,
  manifest: ArtifactManifest,
  manifestSizeBytes: number,
): void {
  const updates = [
    createArtifactManifestUpdate(manifest, manifestSizeBytes),
    ...manifest.artifacts.map(artifact => createArtifactUpdate(artifact)),
  ]
  const lines = updates.map(update => JSON.stringify(update))
  writeFileSync(path, `${lines.join("\n")}\n`)
}

function verifyArtifacts(
  root: string,
  manifest: ArtifactManifest,
  updatesPath: string,
): Record<string, boolean | string> {
  const checks: Record<string, boolean | string> = {}
  checks["manifest:keys"] = hasExactKeys(manifest, DOCUMENT_ARTIFACT_MANIFEST_KEYS)
  checks["manifest:schema_version"] = manifest.schema_version === ARTIFACT_SCHEMA_VERSION
  checks["manifest:kind"] = manifest.kind === ARTIFACT_MANIFEST_KIND
  checks["manifest:artifact_count"] = manifest.artifact_count === manifest.artifacts.length
  checks["manifest:total_size_bytes"] =
    manifest.total_size_bytes === manifest.artifacts.reduce((total, artifact) => total + artifact.size_bytes, 0)
  checks["manifest:contract_package"] =
    manifest.metadata.contract_package === DOCUMENT_ARTIFACT_CONTRACT_PACKAGE
  checks["manifest:contract_version"] =
    manifest.metadata.contract_version === DOCUMENT_ARTIFACT_CONTRACT_VERSION
  for (const artifact of manifest.artifacts) {
    const path = join(root, artifact.relative_path)
    checks[`${artifact.name}:keys`] = hasExactKeys(artifact, DOCUMENT_FILE_ARTIFACT_KEYS)
    checks[`${artifact.name}:exists`] = existsSync(path)
    checks[`${artifact.name}:size`] = statSync(path).size === artifact.size_bytes
    checks[`${artifact.name}:sha256`] = `sha256:${sha256(path)}` === artifact.sha256
    checks[`${artifact.name}:uri`] = artifact.uri === fileUri(path)
  }
  const updateLines = readFileSync(updatesPath, "utf8").trim().split("\n")
  checks["session-updates:count"] = updateLines.length === manifest.artifacts.length + 1
  const manifestUpdate = JSON.parse(updateLines[0]) as ArtifactSessionUpdate
  checks["session-updates:manifest:sessionUpdate"] = manifestUpdate.sessionUpdate === "artifact"
  checks["session-updates:manifest:artifactId"] =
    manifestUpdate._meta.harn.artifactId === artifactManifestId(manifest)
  checks["session-updates:manifest:kind"] = manifestUpdate._meta.harn.kind === ARTIFACT_MANIFEST_KIND
  checks["session-updates:manifest:mimeType"] =
    manifestUpdate._meta.harn.mimeType === ARTIFACT_MANIFEST_MIME_TYPE
  checks["session-updates:manifest:sizeBytes"] =
    manifestUpdate._meta.harn.sizeBytes ===
      statSync(join(root, DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH)).size
  checks["session-updates:manifest:spec"] =
    JSON.stringify(manifestUpdate._meta.harn.spec) === JSON.stringify(manifest)
  checks["session-updates:manifest:contract_package"] =
    manifestUpdate._meta.harn.metadata.contract_package === DOCUMENT_ARTIFACT_CONTRACT_PACKAGE
  checks["session-updates:manifest:contract_version"] =
    manifestUpdate._meta.harn.metadata.contract_version === DOCUMENT_ARTIFACT_CONTRACT_VERSION
  for (let index = 1; index < updateLines.length; index += 1) {
    const update = JSON.parse(updateLines[index]) as ArtifactSessionUpdate
    const artifact = manifest.artifacts[index - 1]
    checks[`session-updates:${index}:sessionUpdate`] = update.sessionUpdate === "artifact"
    checks[`session-updates:${index}:artifactId`] = update._meta.harn.artifactId === artifactId(artifact)
    checks[`session-updates:${index}:kind`] = update._meta.harn.kind === "file"
    checks[`session-updates:${index}:mimeType`] = update._meta.harn.mimeType === artifact.mime_type
    checks[`session-updates:${index}:sizeBytes`] = update._meta.harn.sizeBytes === artifact.size_bytes
    checks[`session-updates:${index}:spec`] = JSON.stringify(update._meta.harn.spec) === JSON.stringify(artifact)
    checks[`session-updates:${index}:manifest`] =
      update._meta.harn.provenance.manifest === DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH
    checks[`session-updates:${index}:contract_package`] =
      update._meta.harn.metadata.contract_package === DOCUMENT_ARTIFACT_CONTRACT_PACKAGE
    checks[`session-updates:${index}:contract_version`] =
      update._meta.harn.metadata.contract_version === DOCUMENT_ARTIFACT_CONTRACT_VERSION
  }
  const png = readFileSync(join(root, "artifacts", "dogfood-chart.png"))
  checks["dogfood-chart.png:signature"] =
    png.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))
  checks["dogfood-chart.png:has-ihdr"] = png.includes(Buffer.from("IHDR", "ascii"))
  checks["dogfood-chart.png:has-iend"] = png.includes(Buffer.from("IEND", "ascii"))
  const pdf = readFileSync(join(root, "artifacts", "dogfood-report.pdf"))
  checks["dogfood-report.pdf:header"] = pdf.subarray(0, 5).toString("ascii") === "%PDF-"
  checks["dogfood-report.pdf:xref"] = pdf.includes(Buffer.from("xref", "ascii"))
  checks["dogfood-report.pdf:title"] = pdf.includes(Buffer.from("Burin/Harn Document Artifact Dogfood"))
  const pdfinfo = spawnSync("pdfinfo", [join(root, "artifacts", "dogfood-report.pdf")], {
    encoding: "utf8",
  })
  checks["dogfood-report.pdf:pdfinfo"] =
    pdfinfo.status === 0 ? true : `skipped_or_failed:${redact(pdfinfo.stderr || pdfinfo.stdout)}`
  const renderPrefix = join(root, "artifacts", "dogfood-render")
  const render = spawnSync("pdftoppm", ["-png", join(root, "artifacts", "dogfood-report.pdf"), renderPrefix], {
    encoding: "utf8",
  })
  const rendered = `${renderPrefix}-1.png`
  checks["dogfood-report.pdf:rendered_png"] =
    render.status === 0 && existsSync(rendered) && statSync(rendered).size > 1024
      ? true
      : `skipped_or_failed:${redact(render.stderr || render.stdout)}`
  return checks
}

function findHeadlessBinary(explicit: string): string {
  const candidates = [
    explicit,
    process.env.BURIN_HEADLESS_BIN ?? "",
    join(repoRoot, "crates", "burin-tui", "target", "debug", "burin"),
    join(repoRoot, "crates", "burin-tui", "target", "release", "burin"),
  ].filter(Boolean)
  for (const candidate of candidates) {
    if (existsSync(candidate)) {
      return candidate
    }
  }
  return ""
}

function runHeadlessPreflight(options: Options, env: Record<string, string>, projectRoot: string): "passed" | "failed" | "skipped" {
  if (options.skipHeadlessPreflight) {
    return "skipped"
  }
  const bin = findHeadlessBinary(options.headlessBin)
  if (!bin) {
    return "skipped"
  }
  const child = spawnSync(
    bin,
    [
      "headless",
      "--project",
      projectRoot,
      "--print-json",
      "preflight",
      "--model",
      options.model,
      "--timeout",
      "45",
      "Generate artifact metadata.",
    ],
    {
      cwd: repoRoot,
      env: {
        ...process.env,
        ...env,
        HARN_SECRET_PROVIDERS: "env",
        BURIN_PIPELINE_DIR: join(repoRoot, "Sources", "BurinCore", "Resources", "pipelines"),
      },
      encoding: "utf8",
      maxBuffer: 4 * 1024 * 1024,
    },
  )
  if (child.status !== 0) {
    writeFileSync(join(projectRoot, "headless-preflight.stderr.txt"), redact(child.stderr || child.stdout))
    return "failed"
  }
  writeFileSync(join(projectRoot, "headless-preflight.json"), child.stdout)
  return "passed"
}

function runHeadlessAgentProbe(options: Options, env: Record<string, string>, projectRoot: string): "passed" | "failed" | "skipped" {
  if (!options.runHeadlessAgent) {
    return "skipped"
  }
  const bin = findHeadlessBinary(options.headlessBin)
  if (!bin) {
    return "skipped"
  }
  const child = spawnSync(
    bin,
    [
      "--project",
      projectRoot,
      "--print-json",
      "agent",
      "--model",
      options.model,
      "--approve",
      "prompt",
      "--timeout",
      "150",
      "--inactivity-timeout",
      "90",
      "--task",
      [
        "Inspect artifacts/manifest.json and artifacts/session-updates.ndjson.",
        "Do not edit files or run network commands.",
        "Reply with a concise statement confirming whether the manifest lists",
        "a harn.artifacts.v1 PDF and PNG with file:// URIs, MIME types, byte sizes, SHA-256 hashes,",
        "a bundle-level artifact_manifest session update, and canonical file _meta.harn artifact session updates.",
      ].join(" "),
    ],
    {
      cwd: projectRoot,
      env: {
        ...process.env,
        ...env,
        HARN_SECRET_PROVIDERS: "env",
        BURIN_PIPELINE_DIR: join(repoRoot, "Sources", "BurinCore", "Resources", "pipelines"),
      },
      encoding: "utf8",
      maxBuffer: 8 * 1024 * 1024,
    },
  )
  writeFileSync(join(projectRoot, "headless-agent-result.json"), child.stdout)
  if (child.stderr.trim()) {
    writeFileSync(join(projectRoot, "headless-agent.stderr.txt"), redact(child.stderr))
  }
  return child.status === 0 ? "passed" : "failed"
}

async function main(): Promise<void> {
  const options = parseArgs(process.argv.slice(2))
  const outputDir = resolve(options.out)
  rmSync(outputDir, { recursive: true, force: true })
  mkdirSync(join(outputDir, "artifacts"), { recursive: true })
  const dotenv = loadDotenv(join(repoRoot, ".env"))
  const headlessPreflight = runHeadlessPreflight(options, dotenv, outputDir)
  const summary =
    options.useOpenAI && !options.offline
      ? await openAIReportSummary(dotenv, options.requireOpenAI)
      : fallbackSummary()
  const artifactDir = join(outputDir, "artifacts")
  createPngChart(join(artifactDir, "dogfood-chart.png"))
  createPdfReport(join(artifactDir, "dogfood-report.pdf"), summary)
  const artifactSpecs = createArtifactSpecs(outputDir)
  const manifest = createManifest(artifactSpecs)
  const updatesPath = join(artifactDir, "session-updates.ndjson")
  const manifestPath = join(outputDir, DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH)
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`)
  writeArtifactUpdates(updatesPath, manifest, statSync(manifestPath).size)
  const headlessAgentProbe = runHeadlessAgentProbe(options, dotenv, outputDir)
  const checks = verifyArtifacts(outputDir, manifest, updatesPath)
  const ok =
    Object.values(checks).every(value => value === true) &&
    headlessPreflight !== "failed" &&
    headlessAgentProbe !== "failed"
  const result: DogfoodResult = {
    ok,
    output_dir: outputDir,
    used_openai: options.useOpenAI && !options.offline && summary !== fallbackSummary(),
    headless_preflight: headlessPreflight,
    headless_agent_probe: headlessAgentProbe,
    manifest,
    checks,
  }
  const text = options.printJson ? JSON.stringify(result) : JSON.stringify(result, null, 2)
  console.log(text)
  if (!ok) {
    process.exitCode = 1
  }
}

main().catch(error => {
  console.error(redact(error instanceof Error ? error.message : String(error)))
  process.exit(1)
})
