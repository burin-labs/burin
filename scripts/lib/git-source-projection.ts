#!/usr/bin/env node

/**
 * Content identity for a Git-owned source projection.
 *
 * Git owns admission: tracked files plus intentional, non-ignored untracked
 * files are source; ignored build/runtime state is not. The filesystem owns
 * the bytes, so dirty edits and additions are reflected without staging.
 */

import { execFileSync, spawnSync } from "node:child_process"
import { createHash, type Hash } from "node:crypto"
import { lstatSync, readFileSync, readlinkSync, realpathSync } from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

export const PIPELINE_SOURCE_ROOTS = [
  "Sources/BurinCore/Resources/pipelines",
  "Sources/BurinCore/Resources/harn-static-check-capabilities.json",
  ".harn-version",
  ".harn-revision",
] as const

const PROJECTION_SCHEMA = "burin.git_source_projection.v1"

function frame(hash: Hash, value: Buffer): void {
  const length = Buffer.allocUnsafe(8)
  length.writeBigUInt64BE(BigInt(value.length))
  hash.update(length)
  hash.update(value)
}

type InventoryEntry = { path: string; indexMode?: string }

function gitOutput(repoRoot: string, args: string[]): Buffer {
  return execFileSync("git", ["-C", repoRoot, ...args], {
    encoding: "buffer",
    maxBuffer: 16 * 1024 * 1024,
    stdio: ["ignore", "pipe", "pipe"],
  })
}

function decodeGitPaths(output: Buffer): string[] {
  const decoded = output.toString("utf8")
  if (!Buffer.from(decoded, "utf8").equals(output)) {
    throw new Error("source inventory contains a path that is not valid UTF-8")
  }
  return decoded.split("\0").filter(Boolean)
}

function gitInventory(repoRoot: string, roots: readonly string[]): InventoryEntry[] {
  const tracked = new Map<string, string>()
  for (const row of decodeGitPaths(
    gitOutput(repoRoot, ["ls-files", "--stage", "--cached", "-z", "--", ...roots]),
  )) {
    const match = /^([0-9]{6}) [0-9a-f]+ ([0-3])\t([\s\S]+)$/.exec(row)
    if (!match) throw new Error(`cannot parse Git source inventory row: ${JSON.stringify(row)}`)
    const [, mode, stage, relative] = match
    if (stage !== "0") {
      throw new Error(`source inventory contains an unmerged path: ${relative}`)
    }
    tracked.set(relative, mode)
  }

  const paths = new Set(tracked.keys())
  for (const relative of decodeGitPaths(
    gitOutput(repoRoot, ["ls-files", "--others", "--exclude-standard", "-z", "--", ...roots]),
  )) {
    paths.add(relative)
  }

  return [...paths]
    .sort((left, right) => Buffer.compare(Buffer.from(left), Buffer.from(right)))
    .map((relative) => ({ path: relative, indexMode: tracked.get(relative) }))
}

function materializesSymlinksAsFiles(repoRoot: string): boolean {
  const result = spawnSync(
    "git",
    ["-C", repoRoot, "config", "--type=bool", "--get", "core.symlinks"],
    { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
  )
  // Git's platform default is to create native symlinks. An explicit false is
  // the only mode in which a tracked 120000 entry's worktree representation is
  // link text in a regular file.
  if (result.status === 1 && result.stdout === "" && result.stderr === "") return false
  if (result.status !== 0) {
    throw new Error(
      `cannot resolve Git core.symlinks (${result.status ?? result.error?.message ?? "no status"}): ${result.stderr.trim()}`,
    )
  }
  return result.stdout.trim() === "false"
}

function missing(error: unknown): boolean {
  return (
    typeof error === "object" &&
    error !== null &&
    "code" in error &&
    (error as { code?: unknown }).code === "ENOENT"
  )
}

/** Hash exact worktree bytes selected by Git's authoritative source view. */
export function gitSourceProjectionFingerprint(
  repoRoot: string,
  roots: readonly string[],
  domain: string,
): string {
  const canonicalRoot = path.resolve(repoRoot)
  const inventory = gitInventory(canonicalRoot, roots)
  const inventorySet = new Set(inventory.map((entry) => entry.path))
  const symlinksAreMaterialized = materializesSymlinksAsFiles(canonicalRoot)
  const hash = createHash("sha256")
  frame(hash, Buffer.from(PROJECTION_SCHEMA))
  frame(hash, Buffer.from(domain))

  for (const { path: relative, indexMode } of inventory) {
    const absolute = path.join(canonicalRoot, ...relative.split("/"))
    frame(hash, Buffer.from(relative))
    // Preserve Git's semantic file kind and the distinction between an
    // intentional untracked input and a tracked one. In particular, a
    // regular-file-to-symlink or executable-bit-only transition must not
    // reuse a source identity just because the current bytes match.
    frame(hash, Buffer.from(indexMode ?? "untracked"))

    let stat
    try {
      stat = lstatSync(absolute)
    } catch (error) {
      if (!missing(error)) throw error
      // A tracked deletion is still meaningful dirty source state. Keep its
      // path in the projection instead of crashing or silently erasing it.
      hash.update("M")
      frame(hash, Buffer.alloc(0))
      continue
    }

    if (indexMode === "160000") {
      throw new Error(`source projection does not admit a submodule entry: ${relative}`)
    }

    // Git's 120000 mode remains authoritative on Windows checkouts configured
    // to materialize symlinks as ordinary files. This keeps one fingerprint
    // across platforms while still honoring a dirty symlink replacement.
    if (stat.isSymbolicLink() || (indexMode === "120000" && symlinksAreMaterialized)) {
      const link = stat.isSymbolicLink()
        ? readlinkSync(absolute, { encoding: "buffer" })
        : readFileSync(absolute)
      const decodedLink = link.toString("utf8")
      if (!Buffer.from(decodedLink, "utf8").equals(link)) {
        throw new Error(`source symlink target is not valid UTF-8: ${relative}`)
      }
      const target = path.resolve(path.dirname(absolute), decodedLink)
      const targetRelative = path.relative(canonicalRoot, target).split(path.sep).join("/")
      if (
        targetRelative === "" ||
        targetRelative === ".." ||
        targetRelative.startsWith("../") ||
        !inventorySet.has(targetRelative)
      ) {
        throw new Error(
          `source symlink ${relative} must resolve to another admitted source file; got ${targetRelative || "."}`,
        )
      }
      hash.update("L")
      frame(hash, link)
      continue
    }

    if (!stat.isFile()) {
      throw new Error(`source inventory entry is not a regular file or symlink: ${relative}`)
    }
    hash.update("F")
    frame(hash, readFileSync(absolute))
  }

  return hash.digest("hex")
}

export function pipelineSourceFingerprint(repoRoot: string): string {
  return gitSourceProjectionFingerprint(repoRoot, PIPELINE_SOURCE_ROOTS, "burin.pipeline_source.v1")
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : ""
if (invokedPath && realpathSync(invokedPath) === realpathSync(fileURLToPath(import.meta.url))) {
  const repoRoot = process.argv[2]
  if (!repoRoot || process.argv.length !== 3) {
    console.error("usage: git-source-projection.ts <repo-root>")
    process.exit(2)
  }
  process.stdout.write(pipelineSourceFingerprint(repoRoot))
}
