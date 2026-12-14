import fs from "node:fs"
import path from "node:path"

import { gateReadFile, gateReadRoots, gateReadsName } from "./gate-evidence.ts"

export const SESSION_UPDATE_GATE = "check-session-update-consumers"
export function sessionUpdateFiles() {
  return {
    generatedSwift: gateReadFile(SESSION_UPDATE_GATE, "generatedSwift"),
    rustConsumer: gateReadFile(SESSION_UPDATE_GATE, "rustConsumer"),
    swiftConsumer: gateReadFile(SESSION_UPDATE_GATE, "swiftConsumer"),
    swiftHost: gateReadFile(SESSION_UPDATE_GATE, "swiftHost"),
    swiftRouter: gateReadFile(SESSION_UPDATE_GATE, "swiftRouter"),
    swiftHandoff: gateReadFile(SESSION_UPDATE_GATE, "swiftHandoff"),
    rustProjection: gateReadFile(SESSION_UPDATE_GATE, "rustProjection"),
  } as const
}

export function swiftTranscriptDir(): string {
  return gateReadRoots(SESSION_UPDATE_GATE)[1]!
}

export function readSessionSource(root: string, relative: string): string {
  return fs.readFileSync(path.join(root, relative), "utf8")
}

function block(source: string, open: string, close: string, label: string): string {
  const start = source.indexOf(open)
  if (start < 0) throw new Error(`${SESSION_UPDATE_GATE}: ${label} is missing \`${open}\``)
  const end = source.indexOf(close, start + open.length)
  if (end < 0) throw new Error(`${SESSION_UPDATE_GATE}: ${label} has no closing \`${close.trim()}\``)
  return source.slice(start, end)
}

function sortedFrom(matches: Iterable<RegExpExecArray>, pick: (match: RegExpExecArray) => string): string[] {
  return [...new Set([...matches].map(pick))].sort()
}

export function generatedRustFiles(root: string): string[] {
  const [RUST_UNION_DIR] = gateReadRoots(SESSION_UPDATE_GATE)
  return fs.readdirSync(path.join(root, RUST_UNION_DIR))
    .filter((entry) => gateReadsName(SESSION_UPDATE_GATE, RUST_UNION_DIR, entry))
    .map((entry) => path.posix.join(RUST_UNION_DIR, entry)).sort()
}

function generatedRustSource(root: string): string {
  return generatedRustFiles(root).map((file) => readSessionSource(root, file)).join("\n")
}

function rustDecoder(source: string): string {
  return block(source, "impl<'de> Deserialize<'de> for ACPTypedSessionUpdate {", "\n}\n", "generated Rust union")
}

export function generatedRustKinds(root: string): string[] {
  return sortedFrom(rustDecoder(generatedRustSource(root)).matchAll(/Some\("([a-z_][a-z0-9_]*)"\) =>/g), (match) => match[1]!)
}

/** Decode the generated wire-kind to Rust-variant mapping, refusing partial reads. */
export function generatedRustVariants(root: string): Map<string, string> {
  const source = generatedRustSource(root)
  const decoder = rustDecoder(source)
  const kinds = generatedRustKinds(root)
  const variants = new Map<string, string>()
  const pattern = /Some\("([a-z_][a-z0-9_]*)"\)\s*=>\s*\([A-Z0-9_]+,\s*\|value\|\s*\{\s*serde_json::from_value\(value\)\.map\(Self::([A-Za-z][A-Za-z0-9_]*)\)\s*\}\)/g
  for (const match of decoder.matchAll(pattern)) {
    if (variants.has(match[1]!)) throw new Error(`duplicate Rust session-update kind ${match[1]}`)
    variants.set(match[1]!, match[2]!)
  }
  const union = block(source, "pub enum ACPTypedSessionUpdate {", "\n}\n", "generated Rust enum")
  const declared = [...union.matchAll(/^\s{4}([A-Za-z][A-Za-z0-9_]*)\([A-Za-z][A-Za-z0-9_]*\),$/gm)].map((match) => match[1]!)
  if (kinds.length === 0 || variants.size !== kinds.length || declared.length !== variants.size ||
      new Set(declared).size !== declared.length || new Set(variants.values()).size !== variants.size ||
      declared.some((variant) => ![...variants.values()].includes(variant))) {
    throw new Error("generated Rust session-update mapping is missing, ambiguous, or unsupported")
  }
  return variants
}

export function generatedSwiftKinds(root: string): string[] {
  const body = block(readSessionSource(root, sessionUpdateFiles().generatedSwift),
    "public enum HarnACPTypedSessionUpdate: Codable, Sendable, Equatable {",
    "\n    public init(from decoder: Decoder) throws {", "generated Swift union")
  return sortedFrom(body.matchAll(/^ {4}case ([a-z_][a-z0-9_]*)\(Harn\w+\)$/gm), (match) => match[1]!)
}

export function rustConsumerKinds(root: string): string[] {
  const body = block(readSessionSource(root, sessionUpdateFiles().rustConsumer),
    "pub const HARN_TYPED_SESSION_UPDATE_KINDS: &[&str] = &[", "\n];\n", "Rust consumer table")
  return sortedFrom(body.matchAll(/"([a-z_][a-z0-9_]*)"/g), (match) => match[1]!)
}

export function swiftConsumerKinds(root: string): string[] {
  const body = block(readSessionSource(root, sessionUpdateFiles().swiftConsumer),
    "    public static func kind(of payload: HarnACPTypedSessionUpdate) -> String {", "\n    }\n", "Swift consumer switch")
  const kinds: string[] = []
  for (const match of body.matchAll(/case \.([a-z_][a-z0-9_]*)(?::| = payload \{) return "([a-z_][a-z0-9_]*)"/g)) {
    if (match[1] !== match[2]) throw new Error(`${SESSION_UPDATE_GATE}: Swift case .${match[1]} reports "${match[2]}"`)
    kinds.push(match[1]!)
  }
  return [...new Set(kinds)].sort()
}
