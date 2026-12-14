// The Harn migration bundle: what changed in Harn between the pin a repin moves
// from and the one it moves to, for the person or agent re-platforming Burin.
//
// One owner builds it for every reader. The repin writes it to the tracked
// `.harn-migration-bundle.md`, the bump PR carries it, and the agentic repair
// loop reads that file before any failure log. It holds, for the exact
// old..new commit range:
//   - every CHANGELOG.md release section the range crosses (fragments already
//     folded by a release);
//   - every changelog.d fragment the new tree adds over the old one (fragments
//     not yet folded, which is the whole story for a `-dev` target);
//   - every merged PR in the range labelled `breaking`, with its Migration
//     section.
// A part that could not be read is named as unread in the bundle, never
// omitted: an empty section must mean "nothing changed", not "not looked at".

import { execFileSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { applyFixes, type MicromarkToken, type Rule } from "markdownlint"
import { lint } from "markdownlint/sync"

import { harnReleaseReadEnv } from "./harn-repin-release-assets.ts"
import { parseHarnVersion, type HarnVersion } from "./harn-version.ts"
import { gitWithTransientRetry } from "./transient-read-retry.ts"

export const HARN_MIGRATION_BUNDLE_FILE = ".harn-migration-bundle.md"
const HARN_REPOSITORY = "burin-labs/harn"
const HARN_REMOTE = `https://github.com/${HARN_REPOSITORY}.git`
const FRAGMENT_RE = /^changelog\.d\/[^/]+\.(breaking|added|changed|deprecated|removed|fixed|security)\.md$/
const FULL_SHA_RE = /^[0-9a-f]{40}$/

export type HarnRangeEnd = {
  version: HarnVersion
  /** The exact commit. Required: the repair loop matches the range by it. */
  revision: string
}

export type ChangelogSection = { version: string; body: string }
export type Fragment = { path: string; body: string }
export type BreakingPullRequest = { number: number; title: string; migration: string | null }

export type HarnMigrationBundleInput = {
  from: HarnRangeEnd
  to: HarnRangeEnd
  changelogSections: readonly ChangelogSection[]
  fragments: readonly Fragment[]
  /** A string names why the breaking-PR lookup could not be read. */
  breaking: readonly BreakingPullRequest[] | { unread: string }
}

function core(version: HarnVersion): number {
  const [major, minor, patch] = version.parts
  return (major * 1_000_000 + minor) * 1_000_000 + patch
}

function isPrerelease(version: HarnVersion): boolean {
  return version.bare.includes("-")
}

/**
 * The released sections a move from `from` to `to` crosses. A pre-release
 * `X.Y.Z-dev` sits before `X.Y.Z`, so it excludes that section as a target and
 * includes it as a source.
 */
export function selectChangelogSections(
  changelog: string,
  from: HarnVersion,
  to: HarnVersion,
): ChangelogSection[] {
  const sections: ChangelogSection[] = []
  const parts = changelog.split(/^(?=## )/m)
  for (const part of parts) {
    const heading = /^## (\S+)/.exec(part)
    const version = heading ? parseHarnVersion(heading[1]) : null
    if (version === null || isPrerelease(version)) continue
    const above = isPrerelease(from) ? core(version) >= core(from) : core(version) > core(from)
    const within = isPrerelease(to) ? core(version) < core(to) : core(version) <= core(to)
    if (above && within) {
      sections.push({ version: version.tag, body: part.replace(/^## \S+[^\n]*\n/, "").trim() })
    }
  }
  return sections
}

/** The body of a PR description's `Migration` heading, or null when absent. */
export function migrationSection(body: string): string | null {
  const match = /^#{1,6}\s*Migration\b[^\n]*\n([\s\S]*?)(?=^#{1,6}\s|(?![\s\S]))/im.exec(body)
  const text = match?.[1].trim() ?? ""
  return text === "" ? null : text
}

/** PR numbers named by squash-merge subjects, `Title (#123)`. */
export function pullRequestNumbers(subjects: readonly string[]): Set<number> {
  const numbers = new Set<number>()
  for (const subject of subjects) {
    const match = /\(#(\d+)\)\s*$/.exec(subject)
    if (match) numbers.add(Number(match[1]))
  }
  return numbers
}

export function renderHarnMigrationBundle(input: HarnMigrationBundleInput): string {
  const { from, to } = input
  const lines = [
    "# Harn migration bundle",
    "",
    `Harn ${from.version.tag} -> ${to.version.tag}. Read this before changing Burin for the new Harn.`,
    "",
    `From revision: ${from.revision}`,
    `To revision: ${to.revision}`,
    "",
    "## Breaking changes",
    "",
  ]
  if ("unread" in input.breaking) {
    lines.push(`UNREAD: the \`breaking\` pull requests could not be listed (${input.breaking.unread}).`)
  } else if (input.breaking.length === 0) {
    lines.push("No merged pull request in this range is labelled `breaking`.")
  } else {
    for (const pr of input.breaking) {
      lines.push(`### #${pr.number} ${pr.title}`, "")
      lines.push(pr.migration ?? "The pull request has no Migration section.", "")
    }
  }
  lines.push("", "## Unreleased changelog fragments", "")
  if (input.fragments.length === 0) {
    lines.push("The new tree adds no changelog fragments.")
  } else {
    for (const fragment of input.fragments) {
      lines.push(`### ${fragment.path}`, "", fragment.body.trim(), "")
    }
  }
  lines.push("", "## Released changelog sections", "")
  if (input.changelogSections.length === 0) {
    lines.push("The range crosses no release.")
  } else {
    for (const section of input.changelogSections) {
      // A release's own `### Fixed` sits one level under its version, or two
      // releases in one range give the bundle sibling duplicate headings.
      lines.push(`### ${section.version}`, "", nestHeadings(section.body), "")
    }
  }
  const markdown = `${lines.join("\n").trimEnd()}\n`
  // Imported release prose can omit fence spacing. Use the same parser and
  // whitespace rules as repository lint without rewriting examples or prose.
  const errors = lint({
    strings: { bundle: markdown },
    customRules: [harnDocumentationLinks(to.revision)],
    config: { default: false, MD012: true, MD031: true, "harn-documentation-link": true },
  }).bundle
  return applyFixes(markdown, errors)
}

function* markdownTokens(tokens: readonly MicromarkToken[]): Generator<MicromarkToken> {
  for (const token of tokens) {
    yield token
    yield* markdownTokens(token.children)
  }
}

function harnDocumentationLinks(revision: string): Rule {
  return {
    names: ["harn-documentation-link"],
    description: "Keep Harn documentation links on the source repository",
    tags: ["links"],
    parser: "micromark",
    function: ({ parsers }, report) => {
      for (const token of markdownTokens(parsers.micromark.tokens)) {
        if (token.type !== "resourceDestinationString" && token.type !== "definitionDestinationString") {
          continue
        }
        const destination = token.text.replace(/^\.\.\//, "")
        if (!destination.startsWith("docs/")) continue
        report({
          lineNumber: token.startLine,
          fixInfo: {
            editColumn: token.startColumn,
            deleteCount: token.text.length,
            insertText: `https://github.com/${HARN_REPOSITORY}/blob/${revision}/${destination}`,
          },
        })
      }
    },
  }
}

/** Push every heading in `body` one level deeper, capped at `######`. */
function nestHeadings(body: string): string {
  return body.replace(/^(#{1,5}) /gm, "#$1 ")
}

type Git = (args: readonly string[]) => string

// Every call can touch the network: the fetch, and each tree or blob a
// commits-only clone fetches on demand.
function gitIn(dir: string): Git {
  return (args) => gitWithTransientRetry(["-C", dir, ...args], { maxBuffer: 64 * 1024 * 1024 })
}

/** A Harn pin: a release tag, or a pre-release at an exact commit. */
export type HarnPin = { version: HarnVersion; revision?: string }

function pinFrom(versionText: string, revisionText: string | null, where: string): HarnPin {
  const version = parseHarnVersion(versionText)
  if (version === null) throw new Error(`${where}: .harn-version does not hold a Harn version`)
  const revision = revisionText?.trim()
  return revision ? { version, revision } : { version }
}

/** The pin committed at `ref`. A bump driver rewrites the tree's pin first, so the old pin is read from git. */
export function committedHarnPin(rootDir: string, ref: string): HarnPin {
  const show = (file: string): string | null => {
    try {
      return execFileSync("git", ["-C", rootDir, "show", `${ref}:${file}`], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "ignore"],
      })
    } catch {
      return null
    }
  }
  const version = show(".harn-version")
  if (version === null) throw new Error(`${ref} has no committed .harn-version`)
  return pinFrom(version, show(".harn-revision"), ref)
}

export function workingTreeHarnPin(rootDir: string): HarnPin {
  const read = (file: string): string | null => {
    const full = path.join(rootDir, file)
    return fs.existsSync(full) ? fs.readFileSync(full, "utf8") : null
  }
  const version = read(".harn-version")
  if (version === null) throw new Error("the working tree has no .harn-version")
  return pinFrom(version, read(".harn-revision"), "working tree")
}

/** The ref a pin names on the Harn remote: its exact commit, or its tag. */
function remoteRef(end: HarnPin): string {
  return end.revision ?? `refs/tags/${end.version.tag}`
}

function readBreakingPullRequests(
  numbers: ReadonlySet<number>,
  env: NodeJS.ProcessEnv,
): BreakingPullRequest[] | { unread: string } {
  if (numbers.size === 0) return []
  let listed: { number: number; title: string; body: string }[]
  try {
    listed = JSON.parse(
      execFileSync(
        "gh",
        [
          "pr", "list", "--repo", HARN_REPOSITORY, "--state", "merged", "--label", "breaking",
          "--limit", "200", "--json", "number,title,body",
        ],
        { encoding: "utf8", env, stdio: ["ignore", "pipe", "pipe"] },
      ),
    ) as { number: number; title: string; body: string }[]
  } catch (error) {
    const stderr = (error as { stderr?: string }).stderr?.trim().split("\n").at(-1)
    return { unread: stderr || (error instanceof Error ? error.message : String(error)) }
  }
  return listed
    .filter((pr) => numbers.has(pr.number))
    .sort((a, b) => a.number - b.number)
    .map((pr) => ({ number: pr.number, title: pr.title, migration: migrationSection(pr.body ?? "") }))
}

/**
 * Reads the range from a commits-only fetch of the public Harn repository.
 */
export function buildHarnMigrationBundle(options: {
  from: HarnPin
  to: HarnPin
  env?: NodeJS.ProcessEnv
}): string {
  const env = options.env ?? { ...process.env, ...harnReleaseReadEnv(process.env) }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "harn-migration-bundle-"))
  try {
    const git = gitIn(dir)
    git(["init", "-q"])
    git(["remote", "add", "origin", HARN_REMOTE])
    // Commits only (about 12 MB for all of Harn): the full history makes
    // `from..to` exact for a tag or a commit pin alike, and git fetches the
    // few trees and blobs read below on demand.
    git([
      "fetch", "-q", "--filter=tree:0", "--no-tags", "origin",
      `${remoteRef(options.from)}:refs/bundle/from`,
      `${remoteRef(options.to)}:refs/bundle/to`,
    ])
    const fromRevision = git(["rev-parse", "refs/bundle/from^{commit}"]).trim()
    const toRevision = git(["rev-parse", "refs/bundle/to^{commit}"]).trim()
    for (const revision of [fromRevision, toRevision]) {
      if (!FULL_SHA_RE.test(revision)) throw new Error(`could not resolve a Harn revision: ${revision}`)
    }
    const subjects = git(["log", "--format=%s", `${fromRevision}..${toRevision}`]).split("\n")
    const fragments = git(["diff", "--name-only", "--diff-filter=A", fromRevision, toRevision, "--", "changelog.d/"])
      .split("\n")
      .filter((file) => FRAGMENT_RE.test(file))
      .sort()
      .map((file) => ({ path: file, body: git(["show", `${toRevision}:${file}`]) }))
    const changelog = git(["show", `${toRevision}:CHANGELOG.md`])
    return renderHarnMigrationBundle({
      from: { version: options.from.version, revision: fromRevision },
      to: { version: options.to.version, revision: toRevision },
      changelogSections: selectChangelogSections(changelog, options.from.version, options.to.version),
      fragments,
      breaking: readBreakingPullRequests(pullRequestNumbers(subjects), env),
    })
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}
