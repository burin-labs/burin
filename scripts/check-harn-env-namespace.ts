// Guards Harn's reserved `HARN_` environment namespace against Burin-owned
// names.
//
// Harn validates every `HARN_*` variable it sees and aborts with
// `HARN-ENV-001` on an unknown name, so a Burin-owned knob parked under that
// prefix breaks any `harn` invocation that inherits it — which is how the
// automated fleet repin broke. Burin-owned configuration
// belongs under `BURIN_`.
//
// Registration is probed against the pinned `harn` binary rather than a
// vendored copy of Harn's registry, so this check cannot drift from the
// runtime that actually enforces the rule.

import { execFile } from "node:child_process"
import { readFileSync } from "node:fs"
import { readFile, stat } from "node:fs/promises"
import { resolve } from "node:path"
import { pathToFileURL } from "node:url"
import { promisify } from "node:util"

const execFileAsync = promisify(execFile)

/**
 * Test seam. Both are normally derived from this file's own location; the guard
 * test points them at a fixture tree so it can assert on the real exit code
 * this gate produces rather than re-implementing its matching rules.
 */
function argValue(flag: string): string | undefined {
  const index = process.argv.indexOf(flag)
  return index === -1 ? undefined : process.argv[index + 1]
}

const repoRoot = resolve(argValue("--root") ?? resolve(import.meta.dirname, ".."))
const harnBinary = resolve(
  argValue("--harn-binary") ?? resolve(repoRoot, "Sources/BurinCore/Resources/bin/harn"),
)

/**
 * Trees where a `HARN_*` token means Burin is setting or reading the name.
 *
 * Data, in one file, because two surfaces need the same answer: this checker
 * scans the roots, and the CI path filter that selects this checker's job must
 * cover them, or a root is scanned by a gate no change to it can trigger. A copy
 * of the list in either consumer would let a new root pass both sides. Read
 * relative to this file, never to `--root`: a fixture tree is a scan target, not
 * the owner of the list.
 */
const SCAN_ROOTS_CONFIG = "config/harn-env-namespace-scan-roots.json"

function readScanPaths(): string[] {
  const at = resolve(import.meta.dirname, SCAN_ROOTS_CONFIG)
  const document: unknown = JSON.parse(readFileSync(at, "utf8"))
  const roots =
    document !== null && typeof document === "object" && !Array.isArray(document)
      ? (document as Record<string, unknown>).scanRoots
      : undefined
  if (
    !Array.isArray(roots) ||
    roots.length === 0 ||
    !roots.every((root) => typeof root === "string" && root.trim() !== "")
  ) {
    throw new Error(`${at}: scanRoots must be a non-empty list of non-empty strings`)
  }
  return roots as string[]
}

export const SCAN_PATHS = readScanPaths()

/**
 * Files whose whole job is naming the legacy variables in order to migrate
 * them away. Flagging these would make the fix indistinguishable from the bug.
 */
const EXEMPT_FILES = [
  "crates/burin-tui/util/src/legacy_env.rs",
  "scripts/harnw",
  "scripts/install-tui.sh",
  "scripts/check-harn-env-namespace.ts",
  // Byte-verified upstream Harn bootstrap sources own these names, not Burin.
  ".github/actions/fetch-harn/vendor/.github/actions/setup-harn/action.yml",
  ".github/actions/fetch-harn/vendor/scripts/bootstrap-harn.sh",
]

/**
 * Only forms that actually put a name into an environment. A bare uppercase
 * token is usually a Rust constant or a shell local, neither of which a harn
 * child can inherit, so matching those would drown the real defect in noise.
 *
 * Shell parameter expansion and command-prefix assignment are not here — they
 * are indistinguishable from local-variable use without per-file context, so
 * `collectShellCandidates` handles them separately.
 */
const ENV_USAGE_PATTERNS = [
  // `export HARN_X`.
  String.raw`export\s+HARN_[A-Z0-9_]+`,
  // Rust process reads/writes and `Command::{env,env_remove}`.
  String.raw`(?:std::)?env::(?:var(?:_os)?|set_var|remove_var)\(\s*"HARN_[A-Z0-9_]+"`,
  String.raw`\.env(?:_remove)?\(\s*"HARN_[A-Z0-9_]+"`,
  // Node `process.env.HARN_X` / `process.env["HARN_X"]` / `env["HARN_X"]`.
  String.raw`process\.env\.HARN_[A-Z0-9_]+`,
  String.raw`(?:process\.env|env)\[\s*["']HARN_[A-Z0-9_]+["']\s*\]`,
  // Swift reads/writes through ProcessInfo or an injected environment record.
  String.raw`(?:ProcessInfo\.processInfo\.)?environment\[\s*"HARN_[A-Z0-9_]+"\s*\]`,
  String.raw`environment\.removeValue\(forKey:\s*"HARN_[A-Z0-9_]+"`,
  // Harn pipelines reading host environment.
  String.raw`harness\.env\.\w+\(\s*"HARN_[A-Z0-9_]+"`,
  // A workflow/action `env:` mapping key.
  String.raw`^\s{2,}HARN_[A-Z0-9_]+:\s`,
]

/**
 * Object records passed as `env: { ... }` or `environment: { ... }`. Matching
 * the containing field first keeps ordinary protocol/catalog object keys out
 * of the namespace decision while covering Node spawn options and Harn process
 * capabilities.
 */
const ENV_RECORD = /\b(?:env|environment)\s*:\s*\{([\s\S]*?)\}/gm
const ENV_RECORD_NAME = /(?:^|[,\n])\s*["']?(HARN_[A-Z0-9_]+)["']?\s*:/gm

/**
 * A fixture tree carries only the trees it needs, and the real repo may drop
 * one. Scanning nothing must throw rather than report a clean pass over an
 * empty surface.
 */
async function existingScanPaths(): Promise<string[]> {
  const present: string[] = []
  for (const path of SCAN_PATHS) {
    try {
      await stat(resolve(repoRoot, path))
      present.push(path)
    } catch {
      // Absent in this tree.
    }
  }
  if (present.length === 0) {
    throw new Error(
      `check:harn-env-namespace: none of the scan paths exist under ${repoRoot}; ` +
        "refusing to report a pass over an empty surface.",
    )
  }
  return present
}

/**
 * Every tracked file under the scan paths. Both passes read this one list so
 * they cannot disagree about what the surface is.
 *
 * Deliberately not `rg`: ripgrep is not installed on every runner this gate
 * has to pass on, and a guard that dies with `spawn rg ENOENT` is a guard that
 * does not run. `git ls-files` ships wherever the checkout does.
 */
async function trackedFiles(): Promise<string[]> {
  const { stdout } = await execFileAsync(
    "git",
    ["ls-files", "-z", "--", ...(await existingScanPaths())],
    { cwd: repoRoot, maxBuffer: 64 * 1024 * 1024 },
  )
  return stdout
    .split("\0")
    .filter((file) => file && !file.endsWith(".harnbc"))
}

/** Reads a tracked file as text; binary or unreadable files scan as empty. */
async function readTracked(file: string): Promise<string> {
  try {
    return await readFile(resolve(repoRoot, file), "utf8")
  } catch {
    return ""
  }
}

async function collectCandidates(files: string[]): Promise<Map<string, string[]>> {
  const found = new Map<string, string[]>()
  const usage = new RegExp(ENV_USAGE_PATTERNS.join("|"), "gm")

  for (const file of files) {
    if (EXEMPT_FILES.includes(file)) continue
    const contents = await readTracked(file)
    if (!contents.includes("HARN_")) continue
    for (const match of contents.matchAll(usage)) {
      const name = /HARN_[A-Z0-9_]+/.exec(match[0])?.[0]
      if (!name) continue
      const known = found.get(name) ?? []
      if (!known.includes(file)) known.push(file)
      found.set(name, known)
    }
    for (const record of contents.matchAll(ENV_RECORD)) {
      for (const match of (record[1] ?? "").matchAll(ENV_RECORD_NAME)) {
        const name = match[1]
        if (!name) continue
        const known = found.get(name) ?? []
        if (!known.includes(file)) known.push(file)
        found.set(name, known)
      }
    }
  }
  return found
}

/**
 * A name assigned at statement position is the file's own variable, not one it
 * expects the caller to supply. `export` is deliberately absent from the
 * leading keywords: it puts the name into every child environment, so it stays
 * a hazard and is already matched by `ENV_USAGE_PATTERNS`.
 */
const LOCAL_ASSIGNMENT =
  /^[ \t]*(?:(?:if|elif|while|until|local|declare|readonly|typeset|!)[ \t]+)*(HARN_[A-Z0-9_]+)=/

/** `${HARN_X}` / `${HARN_X:-default}`: the caller's environment supplies it. */
const EXPANSION_READ = /\$\{(HARN_[A-Z0-9_]+)/g

/**
 * `HARN_X=value cmd ...` — a command prefix, which exports the name into that
 * command. A value opening a command substitution is a local assignment whose
 * `$(...)` runs on, and an assignment ending the line is a plain local; neither
 * reaches a child environment, so neither is matched.
 */
const COMMAND_PREFIX = /^[ \t]*(HARN_[A-Z0-9_]+)=(?!\$\()\S*[ \t]+\S/

/**
 * Shell and workflow files, where `${HARN_X}` is an environment read. The same
 * text in TypeScript or Rust is a template literal over a local constant, which
 * is why this pass is scoped by file type rather than added to the shared
 * pattern list.
 */
function shellFiles(files: string[]): string[] {
  return files.filter((file) => /\.(sh|bash|yml|yaml)$/.test(file))
}

/**
 * The two environment forms that caused the outage and that a
 * context-free pattern cannot separate from local-variable use: a parameter
 * expansion of a name the file never assigns, and a command-prefix assignment.
 */
async function collectShellCandidates(files: string[]): Promise<Map<string, string[]>> {
  const found = new Map<string, string[]>()

  const record = (name: string, file: string): void => {
    const seen = found.get(name) ?? []
    if (!seen.includes(file)) seen.push(file)
    found.set(name, seen)
  }

  for (const file of shellFiles(files)) {
    if (EXEMPT_FILES.includes(file)) continue

    const contents = await readTracked(file)
    if (!contents.includes("HARN_")) continue
    const lines = contents.split("\n")

    const localNames = new Set<string>()
    for (const line of lines) {
      if (/^[ \t]*#/.test(line)) continue

      const prefixed = COMMAND_PREFIX.exec(line)?.[1]
      if (prefixed) record(prefixed, file)

      for (const match of line.matchAll(EXPANSION_READ)) {
        const name = match[1]
        if (!localNames.has(name)) record(name, file)
      }

      // Assignment takes effect only after reads on its right-hand side. A
      // whole-file pre-scan would misclassify `${HARN_X:-default}` followed by
      // `HARN_X=...` as a local and hide the caller-supplied environment read.
      const assigned = LOCAL_ASSIGNMENT.exec(line)?.[1]
      if (assigned) localNames.add(assigned)
    }
  }
  return found
}

/** True when the pinned runtime accepts `name` as one of its own variables. */
async function isRegistered(name: string): Promise<boolean> {
  try {
    await execFileAsync(harnBinary, ["--version"], {
      env: { ...process.env, [name]: "x" },
    })
    return true
  } catch (error) {
    const stderr = String((error as { stderr?: string }).stderr ?? "")
    if (stderr.includes("HARN-ENV-001")) return false
    // Any other failure is not evidence about registration; do not accuse.
    return true
  }
}

async function main(): Promise<number> {
  try {
    await readFile(harnBinary)
  } catch {
    console.error(
      `check:harn-env-namespace: pinned harn binary missing at ${harnBinary}.\n` +
        `Run ./scripts/fetch-harn.sh first.`,
    )
    return 1
  }

  const tracked = await trackedFiles()
  const candidates = await collectCandidates(tracked)
  for (const [name, shellHits] of await collectShellCandidates(tracked)) {
    const merged = candidates.get(name) ?? []
    for (const file of shellHits) if (!merged.includes(file)) merged.push(file)
    candidates.set(name, merged)
  }
  const names = [...candidates.keys()].sort()

  const unregistered: string[] = []
  const concurrency = 8
  for (let index = 0; index < names.length; index += concurrency) {
    const batch = names.slice(index, index + concurrency)
    const results = await Promise.all(
      batch.map(async (name) => [name, await isRegistered(name)] as const),
    )
    for (const [name, registered] of results) {
      if (!registered) unregistered.push(name)
    }
  }

  if (unregistered.length === 0) {
    console.log(
      `check:harn-env-namespace: ok (${names.length} HARN_* references, all registered with Harn)`,
    )
    return 0
  }

  console.error(
    "check:harn-env-namespace: Burin-owned names found in Harn's reserved HARN_ namespace.\n" +
      "Harn rejects unknown HARN_* variables with HARN-ENV-001, so these abort any harn\n" +
      "invocation that inherits them. Rename each to a BURIN_* name.\n",
  )
  for (const name of unregistered) {
    const files = candidates.get(name) ?? []
    const shown = files.slice(0, 4).join(", ")
    const more = files.length > 4 ? ` (+${files.length - 4} more)` : ""
    console.error(`  ${name}\n      ${shown}${more}`)
  }
  return 1
}

const invokedPath = process.argv[1]
if (
  invokedPath !== undefined &&
  import.meta.url === pathToFileURL(resolve(invokedPath)).href
) {
  process.exitCode = await main()
}
