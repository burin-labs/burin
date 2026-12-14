#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails loudly when a tsconfig's declared `compilerOptions.types` packages are
// not installed, so "I could not check this" never reads as "I checked this".
//
// WHY THIS GUARD EXISTS
// `tsc` treats an unresolvable entry in `compilerOptions.types` as a fatal
// program-construction error and stops BEFORE checking any file:
//
//     error TS2688: Cannot find type definition file for 'node'.
//
// That is the entire output. Every genuine type error in the tree — an
// undefined identifier, a syntax error, a use-before-assignment — goes
// unreported, and the one line that IS printed reads like a dependency nit
// rather than "nothing was type-checked" (bc#5726). The editor's tsserver
// resolves differently and fails the other way: it reports the real error as
// one line among a wall of identical-looking `Cannot find name` noise, so the
// same missing install either suppresses the real error or camouflages it.
//
// This is the vacuity class that `lib/gate-evidence.ts` already names for gate
// corpora: a signal that cannot distinguish "not measured" from "measured and
// clean" trains readers to ignore it. The remedy is the same — make the absence
// loud at the point it happens, in a message that cannot be mistaken for a
// defect in the code under test.
//
// Checked surface: the `types` array of the tsconfig named by `--project`,
// read from the file rather than hard-coded, so a new entry is covered by
// default instead of by remembering to update this script.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")

function parseProjectArg(argv: string[]): string {
  const index = argv.indexOf("--project")
  const inline = argv.find((arg) => arg.startsWith("--project="))
  const value = index >= 0 ? argv[index + 1] : inline?.slice("--project=".length)
  if (value === undefined || value === "") {
    throw new Error("preflight-typecheck: usage: preflight-typecheck.ts --project <tsconfig.json>")
  }
  return path.resolve(ROOT_DIR, value)
}

// `compilerOptions.types` entries are type-package specifiers, not paths. TS
// resolves each against every `node_modules/@types` directory from the tsconfig
// directory upward, and a package that ships its own declarations (`vite/client`,
// `vscode`) satisfies an entry from plain `node_modules` instead. Accept either,
// because a false red here is worse than the noise this script exists to remove.
function packageNameOf(entry: string): string {
  const segments = entry.split("/")
  return entry.startsWith("@") ? segments.slice(0, 2).join("/") : segments[0]
}

// TS flattens a scoped package into a single `@types` directory:
// `@scope/pkg` is published as `@types/scope__pkg`.
function typesDirNameOf(packageName: string): string {
  return packageName.startsWith("@")
    ? packageName.slice(1).replace("/", "__")
    : packageName
}

function resolvesFrom(startDir: string, packageName: string): boolean {
  const typesDir = typesDirNameOf(packageName)
  let dir = startDir
  for (;;) {
    const modules = path.join(dir, "node_modules")
    if (
      fs.existsSync(path.join(modules, "@types", typesDir))
      || fs.existsSync(path.join(modules, packageName))
    ) {
      return true
    }
    const parent = path.dirname(dir)
    if (parent === dir) return false
    dir = parent
  }
}

const projectPath = parseProjectArg(process.argv.slice(2))
if (!fs.existsSync(projectPath)) {
  console.error(`preflight-typecheck: no tsconfig at ${projectPath}`)
  process.exit(1)
}

const projectDir = path.dirname(projectPath)
// Strip comments so a commented tsconfig (the repo writes plenty) still parses.
const raw = fs.readFileSync(projectPath, "utf8").replace(/^\s*\/\/.*$/gm, "")
let declaredTypes: string[]
try {
  declaredTypes = JSON.parse(raw)?.compilerOptions?.types ?? []
} catch (error) {
  console.error(`preflight-typecheck: could not parse ${projectPath}: ${String(error)}`)
  process.exit(1)
}

const missing = declaredTypes.filter((entry) => !resolvesFrom(projectDir, packageNameOf(entry)))

if (missing.length > 0) {
  const relativeProject = path.relative(ROOT_DIR, projectPath)
  const subject = missing.length === 1 ? "type package" : "type packages"
  console.error(
    `preflight-typecheck: ${relativeProject} declares ${subject} `
      + `${missing.map((entry) => `'${entry}'`).join(", ")}, which ${missing.length === 1 ? "is" : "are"} not installed, `
      + "so NOTHING was type-checked.\n"
      + "  Run `pnpm run setup:worktree` first. This is not a code error.\n"
      + "  (Without this preflight tsc reports only TS2688 and silently skips every\n"
      + "   real type error in the project — bc#5726.)",
  )
  process.exit(1)
}

console.log(
  `preflight-typecheck: OK — ${declaredTypes.length} declared type package(s) resolve for `
    + `${path.relative(ROOT_DIR, projectPath)}.`,
)
