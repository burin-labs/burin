// Reads package.json scripts with test-file globs expanded, so a suite can name its
// members by pattern instead of a hand-kept list that every new test edits.
import fs from "node:fs"
import path from "node:path"

const TEST_GLOB = /(?<![\w./@-])((?:scripts|crates|Sources|server|site|Tests|tools)\/[\w./@*-]*\*[\w./@*-]*)(?![\w./@*-])/g

/** Replaces each repository glob in a script body with the sorted files it matches. */
export function expandTestGlobs(root: string, body: string): string {
  return body.replace(TEST_GLOB, pattern => {
    const matches = fs.globSync(pattern, { cwd: root }).map(file => file.split(path.sep).join("/")).sort()
    // An empty match would read as a suite that runs nothing and is still green.
    if (matches.length === 0) throw new Error(`package.json glob ${pattern} matches no file`)
    return matches.join(" ")
  })
}

export function readPackageScripts(root: string): Record<string, string> {
  const pkg = JSON.parse(fs.readFileSync(path.join(root, "package.json"), "utf8")) as { scripts?: unknown }
  if (pkg.scripts === null || typeof pkg.scripts !== "object" || Array.isArray(pkg.scripts)) {
    throw new Error(`package.json in ${root} has no scripts object`)
  }
  return Object.fromEntries(Object.entries(pkg.scripts as Record<string, string>)
    .map(([name, body]) => [name, expandTestGlobs(root, body)]))
}
