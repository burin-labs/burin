import fs from "node:fs"
import path from "node:path"

// Every Harn crate pin follows .harn-version (or the one source revision a
// candidate repin names). The provider catalog crate reads the artifact the
// pinned `harn` binary writes, so it cannot lag or lead that binary either.
// Discovery and repinning share this parser.

export type HarnPinKind = "tag" | "rev"

export interface HarnCratePin {
  kind: HarnPinKind
  value: string
}

export interface HarnCratePinLine {
  // 1-based line number within the Cargo.toml body.
  lineNo: number
  // Dependency name (text left of the first `=`), e.g. `harn-serve`.
  crate: string
  // The extracted pin, or null when the harn git line carries no tag/rev pin.
  pin: HarnCratePin | null
}

export interface HarnCratePinFile {
  // Absolute path to the Cargo.toml file.
  path: string
  // POSIX-style path relative to the repo root, for diagnostics.
  relativePath: string
  pins: HarnCratePinLine[]
}

export const DEFAULT_HARN_PIN_SEARCH_ROOTS = ["crates/burin-tui"] as const

const COMMENT_RE = /^\s*#/
// `(?:\.git)?` accepts both the `.../harn"` and `.../harn.git"` URL forms.
const HARN_GIT_RE = /github\.com\/burin-labs\/harn(?:\.git)?"/
// `[^}]*` walks the rest of the inline table (stopping at its closing brace) so
// the tag/rev pin is found regardless of where it sits relative to `features`.
const PIN_RE = /github\.com\/burin-labs\/harn(?:\.git)?"[^}]*\b(tag|rev)\s*=\s*"([^"]+)"/

export function isHarnPinCommentLine(line: string): boolean {
  return COMMENT_RE.test(line)
}

// True for an active (non-comment) dependency line pinning a harn crate by git.
export function isHarnCrateGitLine(line: string): boolean {
  return !isHarnPinCommentLine(line) && HARN_GIT_RE.test(line)
}

export function extractHarnCratePin(line: string): HarnCratePin | null {
  const match = PIN_RE.exec(line)
  if (match === null) {
    return null
  }
  return { kind: match[1] === "rev" ? "rev" : "tag", value: match[2] }
}

// Every active harn crate git pin line in a Cargo.toml body, in file order.
export function readHarnCratePinLines(cargoToml: string): HarnCratePinLine[] {
  const result: HarnCratePinLine[] = []
  cargoToml.split("\n").forEach((line, idx) => {
    if (!isHarnCrateGitLine(line)) {
      return
    }
    result.push({
      lineNo: idx + 1,
      crate: line.split("=")[0].trim(),
      pin: extractHarnCratePin(line),
    })
  })
  return result
}

function toPosixPath(value: string): string {
  return value.split(path.sep).join("/")
}

function collectCargoTomls(dir: string, out: string[]): void {
  let entries: fs.Dirent[]
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true })
  } catch {
    return
  }

  for (const entry of entries) {
    if (entry.name === "target" || entry.name === ".git") {
      continue
    }
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      collectCargoTomls(full, out)
    } else if (entry.isFile() && entry.name === "Cargo.toml") {
      out.push(full)
    }
  }
}

export function findHarnCratePinFiles(
  repoRoot: string,
  searchRoots: readonly string[] = DEFAULT_HARN_PIN_SEARCH_ROOTS,
): HarnCratePinFile[] {
  const cargoTomls: string[] = []
  for (const root of searchRoots) {
    collectCargoTomls(path.join(repoRoot, root), cargoTomls)
  }

  return cargoTomls
    .sort()
    .map((cargoPath) => {
      const pins = readHarnCratePinLines(fs.readFileSync(cargoPath, "utf8"))
      return {
        path: cargoPath,
        relativePath: toPosixPath(path.relative(repoRoot, cargoPath)),
        pins,
      }
    })
    .filter((file) => file.pins.length > 0)
}
