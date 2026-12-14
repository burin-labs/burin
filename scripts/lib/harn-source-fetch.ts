// Shared fetch for arbitrary source files from the pinned Harn repo.
//
// WHY THIS EXISTS
// Several codegen/drift scripts vendor a file from `burin-labs/harn` at the pin
// in `.harn-version` (or the exact `.harn-revision` commit when present):
// `generate-protocol-bindings.ts` pulls `spec/protocol-artifacts/*`, and
// `generate-secret-catalog-swift.ts` pulls the `harn-secret-catalog` crate
// source. They MUST resolve the same pin and speak to GitHub the same way — an
// authenticated `api.github.com` contents request when a token is available (so
// private-repo/rate-limited CI works), an anonymous `raw.githubusercontent.com`
// request otherwise, and never the token in argv. Keeping that in one module
// stops the fetch logic from forking per script and drifting apart.

import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { parseHarnVersion } from "./harn-version.ts"
import {
  formatSourceFetchFailure,
  SOURCE_FETCH_EXIT_CODE,
} from "./source-fetch-failure.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..", "..")
const VERSION_FILE = path.join(ROOT_DIR, ".harn-version")
const SOURCE_REVISION_FILE = path.join(ROOT_DIR, ".harn-revision")
const HARN_SOURCE_CACHE_DIR = path.join(ROOT_DIR, ".harn-tmp", "harn-source-cache")

/**
 * Run a script body, and report a download failure as itself.
 *
 * Every consumer of this module is a codegen or drift check whose exit 1 means
 * "the projection differs". A fetch that never produced the artifact proves
 * nothing about the projection, so it must not leave by that door.
 */
export function guardSourceFetch(body: () => void): void {
  try {
    body()
  } catch (error) {
    if (!(error instanceof HarnSourceFetchError)) {
      throw error
    }
    process.stderr.write(`${error.reportLine}\n`)
    process.stderr.write(`error: ${error.message}\n`)
    process.stderr.write("hint: pnpm run setup:worktree caches pinned Harn sources so this check needs no network\n")
    process.exit(SOURCE_FETCH_EXIT_CODE)
  }
}

/**
 * A download that did not produce the artifact.
 *
 * It carries what the incident on 2026-09-22 could not answer afterwards: the
 * URL, curl's own exit code and diagnostic, and how many attempts it made.
 * The helper used to hand curl's stderr to the parent and keep none of it, so
 * the thrown error said only `Command failed: curl ...`. The failure that
 * occurred printed no `curl: (N)` line at all, and by the time anyone looked
 * there was nothing left to read.
 */
export class HarnSourceFetchError extends Error {
  readonly url: string
  readonly exitCode: number | undefined
  readonly signal: string | undefined
  readonly attempts: number | undefined
  readonly diagnostic: string

  constructor(init: {
    url: string
    exitCode: number | undefined
    signal: string | undefined
    attempts: number | undefined
    diagnostic: string
  }) {
    super(
      `failed to download ${init.url}: ${describeFetchFailure(init.exitCode, init.signal)}` +
        `${init.diagnostic ? ` - ${init.diagnostic}` : " - curl produced no diagnostic"}`,
    )
    this.name = "HarnSourceFetchError"
    this.url = init.url
    this.exitCode = init.exitCode
    this.signal = init.signal
    this.attempts = init.attempts
    this.diagnostic = init.diagnostic
  }

  /** The machine-readable line the check harness reads for detail. */
  get reportLine(): string {
    return formatSourceFetchFailure({
      url: this.url,
      error: describeFetchFailure(this.exitCode, this.signal),
      attempts: this.attempts === undefined ? "unknown" : String(this.attempts),
      diagnostic: this.diagnostic,
    })
  }
}

/**
 * Name the error class, including the case that has no class.
 *
 * A curl that exits without printing is the shape that made the incident
 * unreadable, so it gets a name of its own rather than an empty string.
 */
function describeFetchFailure(exitCode: number | undefined, signal: string | undefined): string {
  if (signal) {
    return `curl killed by ${signal}`
  }
  if (exitCode === undefined) {
    return "curl did not run"
  }
  return `curl exit ${exitCode}`
}

const CURL_BASE_ARGS = [
  "--fail",
  "--show-error",
  "--silent",
  "--location",
]
// Every request here is an idempotent GET of an immutable path (a pinned tag or
// commit), so no response code is worth failing fast on: a 4xx that is really a
// hard error (missing path, bad token) fails identically after the bounded
// retries, while an edge/proxy status outside curl's default transient set (it
// covers 408/429/5xx, not e.g. a sporadic 400) would otherwise red a required
// codegen gate that the branch does not own. `--retry-all-errors` is safe only
// because of that idempotence; `--retry-max-time` bounds the whole ladder.
const CURL_RETRY_ARGS = [
  "--retry",
  "4",
  "--retry-delay",
  "2",
  "--retry-max-time",
  "120",
  "--retry-connrefused",
  "--retry-all-errors",
]

/**
 * How many times curl attempted the transfer, counted from its own output.
 *
 * curl writes one `curl: (N)` line per failed attempt under `--show-error`,
 * so the lines ARE the attempts. The obvious alternative, the `num_retries`
 * write-out variable, needs curl 8.9 and prints `unknown --write-out
 * variable` on anything older, which would have made this field permanently
 * absent on the machine the incident happened on while looking implemented.
 *
 * `undefined` means curl produced no diagnostic at all, which is a fact worth
 * keeping rather than rounding to zero: it is the shape the 2026-09-22
 * failure had, and it is how a killed or never-started curl looks.
 */
function countCurlAttempts(stderr: string): number | undefined {
  const matches = stderr.match(/^curl: \(\d+\)/gm)
  return matches ? matches.length : undefined
}

interface CurlRequest {
  url: string
  headers: string[]
}

// The exact Harn ref codegen vendors from: the `.harn-revision` commit when it
// exists (prerelease builds pin a source commit), else the `.harn-version` tag.
export function readPinnedHarnRef(): string {
  if (fs.existsSync(SOURCE_REVISION_FILE)) {
    const revision = fs.readFileSync(SOURCE_REVISION_FILE, "utf8").trim()
    if (!revision) {
      throw new Error(`${SOURCE_REVISION_FILE} is empty`)
    }
    if (!/^[0-9a-f]{40}$/i.test(revision)) {
      throw new Error(`unexpected harn source revision pin: ${revision}`)
    }
    return revision.toLowerCase()
  }

  if (!fs.existsSync(VERSION_FILE)) {
    throw new Error(`missing ${VERSION_FILE}`)
  }
  const version = fs.readFileSync(VERSION_FILE, "utf8").trim()
  if (!version) {
    throw new Error(`${VERSION_FILE} is empty`)
  }
  const parsed = parseHarnVersion(version)
  if (parsed === null) {
    throw new Error(`unexpected harn version pin: ${version}`)
  }
  return parsed.tag
}

function githubToken(): string {
  return (process.env.GITHUB_TOKEN ?? process.env.GH_TOKEN ?? "").trim()
}

function curlConfigEscape(value: string): string {
  return value.replace(/\\/g, "\\\\").replace(/"/g, '\\"')
}

function harnRepoFileRequest(repoRelativePath: string, harnRef: string): CurlRequest {
  const token = githubToken()
  if (token) {
    const encodedRef = encodeURIComponent(harnRef)
    return {
      url:
        `https://api.github.com/repos/burin-labs/harn/contents/${repoRelativePath}` +
        `?ref=${encodedRef}`,
      headers: [
        `Authorization: Bearer ${token}`,
        "Accept: application/vnd.github.raw",
        "X-GitHub-Api-Version: 2022-11-28",
        "User-Agent: burin-harn-source-fetch",
      ],
    }
  }
  return {
    url: `https://raw.githubusercontent.com/burin-labs/harn/${harnRef}/${repoRelativePath}`,
    headers: [],
  }
}

function curlText(request: CurlRequest): string {
  // Hand off to curl so this works the same way fetch-harn.sh does in CI (where
  // Node's global fetch is not always available and where corporate proxies are
  // configured via curl's env vars). Auth headers go through a 0600 --config
  // file so the token never lands in argv or process listings.
  let configDir = ""
  let args = CURL_BASE_ARGS.concat(CURL_RETRY_ARGS)
  try {
    if (request.headers.length > 0) {
      configDir = fs.mkdtempSync(path.join(os.tmpdir(), "burin-harn-source-curl-"))
      const configPath = path.join(configDir, "curl.conf")
      const config = request.headers
        .map((header) => `header = "${curlConfigEscape(header)}"`)
        .join("\n")
      fs.writeFileSync(configPath, `${config}\n`, { mode: 0o600 })
      args = args.concat(["--config", configPath])
    }
    const result = spawnSync("curl", args.concat([request.url]), {
      encoding: "utf8",
      maxBuffer: 32 * 1024 * 1024,
    })
    const stderr = result.stderr ?? ""
    const attempts = countCurlAttempts(stderr)
    if (result.error || result.status !== 0 || result.signal) {
      throw new HarnSourceFetchError({
        url: request.url,
        exitCode: result.status ?? undefined,
        signal: result.signal ?? undefined,
        attempts,
        diagnostic: stderr.trim(),
      })
    }
    return result.stdout ?? ""
  } finally {
    if (configDir) {
      fs.rmSync(configDir, { recursive: true, force: true })
    }
  }
}

// Download one file from the pinned Harn repo, normalized to LF so a
// Windows-checked-out artifact still round-trips byte-for-byte against the
// canonical Unix copy. `repoRelativePath` is POSIX-style, e.g.
// `spec/protocol-artifacts/HarnProtocol.swift`.
export function fetchHarnRepoFile(repoRelativePath: string, harnRef?: string): string {
  const ref = harnRef ?? readPinnedHarnRef()
  // A file at a pinned tag or commit never changes, so a copy fetched once
  // (for example by Smart Ship's setup, outside the repair sandbox) serves a
  // confined verifier that has no network.
  const immutable = /^[0-9a-f]{40}$/.test(ref) || parseHarnVersion(ref, true) !== null
  const cached = immutable
    ? path.join(HARN_SOURCE_CACHE_DIR, ref, ...repoRelativePath.split("/"))
    : ""
  if (cached && fs.existsSync(cached)) {
    return fs.readFileSync(cached, "utf8")
  }
  const request = harnRepoFileRequest(repoRelativePath, ref)
  // The typed error already names the URL, the class and the retry count, so
  // rewrapping it here would only bury those fields inside a string.
  const text = curlText(request).replace(/\r\n/g, "\n")
  if (!cached) {
    return text
  }
  fs.mkdirSync(path.dirname(cached), { recursive: true })
  const staged = `${cached}.${process.pid}.tmp`
  fs.writeFileSync(staged, text)
  fs.renameSync(staged, cached)
  return text
}
