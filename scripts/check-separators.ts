// Fails when UI source draws a middle dot (or a bullet used inline) as a
// separator. The rule and the replacements live in docs/design/separators.md.
//
// Scope: Swift under Sources/, Rust under crates/burin-tui/, and TypeScript
// under site/src and burin-portal/src. Comments, tests and model
// prompts are out of scope. A line that is not a separator (a gauge fill, say)
// carries `allow-middot` with the reason.

import { execFileSync } from "node:child_process"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import path from "node:path"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")

// Owned by another in-flight change (PR #12696); remove once it lands.
const PENDING_FILES = [
  "Sources/BurinApp/Views/Sidebar/RunTimelineView.swift",
  "Sources/BurinApp/Views/Sidebar/TestbenchReplay",
  "Sources/BurinApp/Views/Sidebar/TestbenchTape",
  "RunTapeBranchRunner",
]

const MIDDOT = /·|\\u\{0*b7\}|\\u00b7|&middot;|&#183;/i
// A bullet or ring operator between two words is a separator. A list marker is
// not: a `•` that starts a string or follows only indentation (`"  • item"`) is
// allowed, and the pattern needs a word character before the bullet.
const INLINE_BULLET = /[^\s"`'] [•∙] \S/

const SCOPES: Array<{ pathspec: string[]; test: (file: string) => boolean }> = [
  { pathspec: ["Sources/*.swift"], test: () => true },
  { pathspec: ["crates/burin-tui/*.rs"], test: (f) => !/(^|\/)(tests?|target)\/|_tests?\.rs$|\/tests\.rs$/.test(f) },
  {
    pathspec: ["site/src/*.ts", "site/src/*.tsx", "burin-portal/src/*.ts", "burin-portal/src/*.tsx"],
    test: (f) => !/\.test\.tsx?$|__tests__\//.test(f),
  },
]

export function scan(file: string, text: string): string[] {
  const hits: string[] = []
  const isRust = file.endsWith(".rs")
  const lines = text.split("\n")
  // A `#[cfg(test)]` item (a module, a function, or a lone `use`) is skipped to
  // its end. The scan carries on after it, because production code follows.
  let skipping = false
  let depth = 0
  let opened = false
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]
    const trimmed = line.trimStart()
    if (isRust && !skipping && trimmed.startsWith("#[cfg(test)]")) {
      skipping = true
      depth = 0
      opened = false
    }
    if (skipping) {
      for (const ch of line) {
        if (ch === "{") {
          depth++
          opened = true
        } else if (ch === "}") {
          depth--
        }
      }
      if (opened ? depth <= 0 : line.trimEnd().endsWith(";")) skipping = false
      continue
    }
    if (trimmed.startsWith("//") || trimmed.startsWith("*") || trimmed.startsWith("/*")) continue
    if (line.includes("allow-middot")) continue
    if (MIDDOT.test(line) || INLINE_BULLET.test(line)) {
      hits.push(`${file}:${String(i + 1)}: ${trimmed.slice(0, 120)}`)
    }
  }
  return hits
}

function main(): number {
  const hits: string[] = []
  for (const scope of SCOPES) {
    const files = execFileSync("git", ["ls-files", "-co", "--exclude-standard", "--", ...scope.pathspec], {
      cwd: root,
      encoding: "utf8",
    })
      .split("\n")
      .filter((f) => f !== "" && scope.test(f) && !PENDING_FILES.some((p) => f.includes(p)))
    for (const file of files) {
      hits.push(...scan(file, readFileSync(path.join(root, file), "utf8")))
    }
  }
  if (hits.length > 0) {
    console.error("Separator glyphs in UI source. Join metadata with the surface's helper (see docs/design/separators.md):")
    for (const hit of hits) console.error(`  ${hit}`)
    return 1
  }
  console.log("check-separators: no separator glyphs in UI source")
  return 0
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  process.exit(main())
}
