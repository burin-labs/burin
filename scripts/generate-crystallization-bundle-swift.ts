#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Projects Harn's crystallization bundle manifest (`candidate.json`) into
// Swift Codable types so the IDE's learned-workflow inbox reads the exact
// schema the pinned Harn writes, instead of a hand-written mirror that drifts
// (#13069: Harn moved to schema_version 2 and the mirror kept refusing it).
//
// SOURCE: the serde types in `crates/harn-vm/src/orchestration/crystallize/`
// (`types.rs` and `bundle.rs`) in `burin-labs/harn`, at the pin in
// `.harn-version` (or the exact `.harn-revision` commit). Harn publishes no
// JSON schema for the bundle, so its serde structs ARE the contract: Harn's
// own `crystallize validate` deserializes `CrystallizationBundleManifest`
// from them. This follows `generate-secret-catalog-swift.ts`, which projects
// another pinned Harn crate's Rust source the same way.
//
// The parser accepts only the rustfmt'd shapes these files use: `pub struct`
// with `pub name: Type,` fields, unit `pub enum`s with
// `#[serde(rename_all = "snake_case")]`, and the serde attributes listed
// below. Anything else reachable from the manifest fails the generator, so a
// Harn change it cannot represent stops here rather than vendoring a partial
// mirror.
//
// Run `--check` to fail when the committed Swift file is stale for the pin.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

import {
  fetchHarnRepoFile,
  guardSourceFetch,
  readPinnedHarnRef,
} from "./lib/harn-source-fetch.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const SOURCE_DIR = "crates/harn-vm/src/orchestration/crystallize"
const SOURCE_FILES = [`${SOURCE_DIR}/types.rs`, `${SOURCE_DIR}/bundle.rs`]
const ROOT_TYPE = "CrystallizationBundleManifest"
const DESTINATION_REL = "Sources/BurinCore/Harn/CrystallizationBundleManifest.generated.swift"
const DESTINATION = path.join(ROOT_DIR, DESTINATION_REL)

// Types the manifest references from outside the crystallize module. Each is
// carried as raw JSON; nothing in Burin reads inside them.
const OPAQUE_TYPES = new Map<string, string>([
  ["ReplayOracleReport", "replay oracle evidence (orchestration/replay_oracle.rs)"],
])

const SWIFT_RESERVED = new Set([
  "associatedtype", "class", "default", "defer", "deinit", "enum", "extension", "func", "import",
  "init", "inout", "internal", "let", "operator", "private", "protocol", "public", "repeat",
  "return", "self", "static", "struct", "subscript", "super", "switch", "type", "typealias", "var",
  "where", "while",
])

type RustType =
  | { kind: "scalar"; swift: string; zero: string }
  | { kind: "json" }
  | { kind: "option"; inner: RustType }
  | { kind: "vec"; inner: RustType }
  | { kind: "map"; value: RustType }
  | { kind: "named"; name: string }

interface Field {
  name: string
  key: string
  type: RustType
  docs: string[]
  /** Harn may omit this field (`skip_serializing_if`). */
  skipsSerializing: boolean
}

interface StructDecl {
  kind: "struct"
  name: string
  docs: string[]
  fields: Field[]
  source: string
}

interface EnumDecl {
  kind: "enum"
  name: string
  docs: string[]
  variants: { name: string; raw: string; docs: string[]; isDefault: boolean }[]
  source: string
}

type Decl = StructDecl | EnumDecl

interface BundleConstant {
  rustName: string
  swiftName: string
  swiftType: string
  literal: string
}

function fail(message: string): never {
  throw new Error(`${message}\nupdate scripts/generate-crystallization-bundle-swift.ts to represent it`)
}

function camelCase(snake: string): string {
  const lower = snake.toLowerCase()
  return lower.replace(/_([a-z0-9])/g, (_, ch: string) => ch.toUpperCase())
}

function swiftTypeName(rustName: string): string {
  return rustName.startsWith("Crystallization") ? rustName : `Crystallization${rustName}`
}

function swiftIdentifier(name: string): string {
  return SWIFT_RESERVED.has(name) ? `\`${name}\`` : name
}

function snakeCase(pascal: string): string {
  return pascal.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase()
}

function splitTopLevel(text: string): string[] {
  const parts: string[] = []
  let depth = 0
  let start = 0
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    if (ch === "<") depth += 1
    else if (ch === ">") depth -= 1
    else if (ch === "," && depth === 0) {
      parts.push(text.slice(start, i).trim())
      start = i + 1
    }
  }
  parts.push(text.slice(start).trim())
  return parts.filter((part) => part.length > 0)
}

const INTEGER_TYPES = new Set(["u8", "u16", "u32", "u64", "usize", "i8", "i16", "i32", "i64", "isize"])

function parseType(text: string, where: string): RustType {
  const match = text.trim().match(/^([A-Za-z_][\w:]*)(?:<(.*)>)?$/)
  if (!match) fail(`${where}: unsupported Rust type \`${text}\``)
  const name = match[1].split("::").at(-1)!
  const args = match[2] === undefined ? [] : splitTopLevel(match[2])
  if (args.length === 0) {
    if (name === "String") return { kind: "scalar", swift: "String", zero: '""' }
    if (name === "bool") return { kind: "scalar", swift: "Bool", zero: "false" }
    if (INTEGER_TYPES.has(name)) return { kind: "scalar", swift: "Int", zero: "0" }
    if (name === "f32" || name === "f64") return { kind: "scalar", swift: "Double", zero: "0" }
    if (name === "JsonValue" || name === "Value") return { kind: "json" }
    return { kind: "named", name }
  }
  if (name === "Option" && args.length === 1) return { kind: "option", inner: parseType(args[0], where) }
  if (name === "Vec" && args.length === 1) return { kind: "vec", inner: parseType(args[0], where) }
  if ((name === "BTreeMap" || name === "HashMap") && args.length === 2 && args[0] === "String") {
    return { kind: "map", value: parseType(args[1], where) }
  }
  return fail(`${where}: unsupported Rust type \`${text}\``)
}

function serdeArgs(attribute: string): string[] {
  const match = attribute.match(/^#\[serde\((.*)\)\]$/)
  return match ? splitTopLevel(match[1]) : []
}

/** Split leading `///` docs and `#[...]` attributes from a declaration. */
function readPrelude(lines: string[], end: number): { docs: string[]; attributes: string[] } {
  const docs: string[] = []
  const attributes: string[] = []
  for (let i = end - 1; i >= 0; i -= 1) {
    const line = lines[i].trim()
    if (line.startsWith("///")) docs.unshift(line.replace(/^\/\/\/ ?/, ""))
    else if (line.startsWith("#[")) attributes.unshift(line)
    else break
  }
  return { docs, attributes }
}

function derivesSerde(attributes: string[]): boolean {
  const derive = attributes.find((attr) => attr.startsWith("#[derive("))
  return derive !== undefined && /\bSerialize\b/.test(derive) && /\bDeserialize\b/.test(derive)
}

function parseStruct(name: string, body: string[], prelude: { docs: string[]; attributes: string[] }, source: string): StructDecl {
  for (const attr of prelude.attributes) {
    for (const arg of serdeArgs(attr)) {
      if (arg !== "default") fail(`${source}: struct ${name} uses unsupported #[serde(${arg})]`)
    }
  }
  const fields: Field[] = []
  let docs: string[] = []
  let attributes: string[] = []
  for (const raw of body) {
    const line = raw.trim()
    if (line.length === 0) continue
    if (line.startsWith("///")) {
      docs.push(line.replace(/^\/\/\/ ?/, ""))
      continue
    }
    if (line.startsWith("//")) continue
    if (line.startsWith("#[")) {
      attributes.push(line)
      continue
    }
    const match = line.match(/^pub (\w+): (.+),$/)
    if (!match) fail(`${source}: struct ${name} has an unsupported field line \`${line}\``)
    let key = match[1]
    let skipsSerializing = false
    for (const attr of attributes) {
      // Schema annotations do not change serde's wire representation.
      if (/^#\[schemars\(.*\)\]$/.test(attr)) continue
      if (!attr.startsWith("#[serde(")) fail(`${source}: ${name}.${match[1]} has unsupported attribute ${attr}`)
      for (const arg of serdeArgs(attr)) {
        const rename = arg.match(/^rename = "([^"]+)"$/)
        if (rename) key = rename[1]
        else if (arg.startsWith("skip_serializing_if")) skipsSerializing = true
        else if (arg !== "default") {
          fail(`${source}: ${name}.${match[1]} uses unsupported #[serde(${arg})]`)
        }
      }
    }
    fields.push({
      name: camelCase(match[1]),
      key,
      type: parseType(match[2], `${source}: ${name}.${match[1]}`),
      docs,
      skipsSerializing,
    })
    docs = []
    attributes = []
  }
  return { kind: "struct", name, docs: prelude.docs, fields, source }
}

function parseEnum(name: string, body: string[], prelude: { docs: string[]; attributes: string[] }, source: string): EnumDecl {
  const serde = prelude.attributes.flatMap(serdeArgs)
  if (serde.length !== 1 || serde[0] !== 'rename_all = "snake_case"') {
    fail(`${source}: enum ${name} must be #[serde(rename_all = "snake_case")], found [${serde.join(", ")}]`)
  }
  const variants: EnumDecl["variants"] = []
  let docs: string[] = []
  let isDefault = false
  for (const raw of body) {
    const line = raw.trim()
    if (line.length === 0) continue
    if (line.startsWith("///")) {
      docs.push(line.replace(/^\/\/\/ ?/, ""))
      continue
    }
    if (line.startsWith("//")) continue
    if (line === "#[default]") {
      isDefault = true
      continue
    }
    const match = line.match(/^(\w+),$/)
    if (!match) fail(`${source}: enum ${name} has an unsupported variant line \`${line}\``)
    variants.push({ name: match[1], raw: snakeCase(match[1]), docs, isDefault })
    docs = []
    isDefault = false
  }
  return { kind: "enum", name, docs: prelude.docs, variants, source }
}

export function parseDecls(text: string, source: string): Map<string, Decl> {
  const lines = text.split("\n")
  const decls = new Map<string, Decl>()
  for (let i = 0; i < lines.length; i += 1) {
    const header = lines[i].match(/^pub (struct|enum) (\w+) \{$/)
    if (!header) continue
    const end = lines.findIndex((line, index) => index > i && line === "}")
    if (end < 0) fail(`${source}: ${header[2]} has no closing brace`)
    const prelude = readPrelude(lines, i)
    if (derivesSerde(prelude.attributes)) {
      const body = lines.slice(i + 1, end)
      const decl = header[1] === "struct"
        ? parseStruct(header[2], body, prelude, source)
        : parseEnum(header[2], body, prelude, source)
      decls.set(decl.name, decl)
    }
    i = end
  }
  return decls
}

function parseBundleConstants(text: string): BundleConstant[] {
  const constants: BundleConstant[] = []
  for (const match of text.matchAll(/^pub const (BUNDLE_\w+): (&str|u32) = ("[^"]*"|\d+);$/gm)) {
    constants.push({
      rustName: match[1],
      swiftName: camelCase(match[1].replace(/^BUNDLE_/, "")),
      swiftType: match[2] === "u32" ? "Int" : "String",
      literal: match[3],
    })
  }
  for (const required of ["BUNDLE_SCHEMA", "BUNDLE_SCHEMA_VERSION", "BUNDLE_MANIFEST_FILE"]) {
    if (!constants.some((constant) => constant.rustName === required)) {
      fail(`types.rs no longer declares \`pub const ${required}\``)
    }
  }
  return constants
}

function referencedNames(type: RustType): string[] {
  switch (type.kind) {
    case "named": return [type.name]
    case "option":
    case "vec": return referencedNames(type.inner)
    case "map": return referencedNames(type.value)
    default: return []
  }
}

/** Every declaration reachable from the manifest, in first-reference order. */
function reachable(decls: Map<string, Decl>): Decl[] {
  const order: Decl[] = []
  const seen = new Set<string>()
  const visit = (name: string, from: string): void => {
    if (seen.has(name) || OPAQUE_TYPES.has(name)) return
    const decl = decls.get(name)
    if (!decl) fail(`${from} references ${name}, which is not a serde type in ${SOURCE_FILES.join(" or ")}`)
    seen.add(name)
    order.push(decl)
    if (decl.kind === "struct") {
      for (const field of decl.fields) {
        for (const ref of referencedNames(field.type)) visit(ref, `${name}.${field.name}`)
      }
    }
  }
  visit(ROOT_TYPE, "the manifest root")
  return order
}

function swiftType(type: RustType): string {
  switch (type.kind) {
    case "scalar": return type.swift
    case "json": return "JSONValue"
    case "option": return `${swiftType(type.inner)}?`
    case "vec": return `[${swiftType(type.inner)}]`
    case "map": return `[String: ${swiftType(type.value)}]`
    case "named": return OPAQUE_TYPES.has(type.name) ? "JSONValue" : swiftTypeName(type.name)
  }
}

function zeroValue(type: RustType, decls: Map<string, Decl>): string {
  switch (type.kind) {
    case "scalar": return type.zero
    case "json": return ".null"
    case "option": return "nil"
    case "vec": return "[]"
    case "map": return "[:]"
    case "named": {
      if (OPAQUE_TYPES.has(type.name)) return ".null"
      const decl = decls.get(type.name)!
      if (decl.kind === "struct") return `${swiftTypeName(decl.name)}()`
      const fallback = decl.variants.find((variant) => variant.isDefault)
      if (!fallback) fail(`enum ${decl.name} has no #[default] variant but is used as a defaulted field`)
      return `.${camelCase(fallback.raw)}`
    }
  }
}

function pushDocs(lines: string[], docs: string[], indent: string): void {
  for (const doc of docs) lines.push(doc.length === 0 ? `${indent}///` : `${indent}/// ${doc}`)
}

function renderStruct(decl: StructDecl, decls: Map<string, Decl>): string[] {
  const swiftName = swiftTypeName(decl.name)
  const lines: string[] = []
  pushDocs(lines, decl.docs, "")
  lines.push(`/// Harn \`${decl.name}\` (${path.posix.basename(decl.source)}).`)
  lines.push(`public struct ${swiftName}: Codable, Sendable, Equatable, Hashable {`)
  for (const field of decl.fields) {
    pushDocs(lines, field.docs, "    ")
    lines.push(`    public let ${swiftIdentifier(field.name)}: ${swiftType(field.type)}`)
  }
  lines.push("")
  if (decl.fields.length === 0) {
    lines.push("    public init() {}")
  } else {
    lines.push("    public init(")
    decl.fields.forEach((field, index) => {
      const comma = index === decl.fields.length - 1 ? "" : ","
      lines.push(`        ${swiftIdentifier(field.name)}: ${swiftType(field.type)} = ${zeroValue(field.type, decls)}${comma}`)
    })
    lines.push("    ) {")
    for (const field of decl.fields) lines.push(`        self.${field.name} = ${swiftIdentifier(field.name)}`)
    lines.push("    }")
  }
  lines.push("")
  lines.push("    enum CodingKeys: String, CodingKey {")
  for (const field of decl.fields) {
    lines.push(field.key === field.name
      ? `        case ${swiftIdentifier(field.name)}`
      : `        case ${swiftIdentifier(field.name)} = "${field.key}"`)
  }
  lines.push("    }")
  lines.push("")
  lines.push("    public init(from decoder: Decoder) throws {")
  lines.push("        let container = try decoder.container(keyedBy: CodingKeys.self)")
  for (const field of decl.fields) {
    const key = `.${swiftIdentifier(field.name)}`
    // Harn writes every non-Option field, so the importer requires each one and
    // rejects an explicit null. Serde defaults only cover hand-written input, and
    // several (generator, rollout policy) are not zero values Swift could mirror.
    if (field.type.kind === "option") {
      lines.push(`        self.${field.name} = try container.decodeIfPresent(${swiftType(field.type.inner)}.self, forKey: ${key})`)
    } else if (field.skipsSerializing) {
      fail(`${decl.source}: ${decl.name}.${field.key} is a non-Option field Harn may omit; the importer requires it`)
    } else {
      lines.push(`        self.${field.name} = try container.decode(${swiftType(field.type)}.self, forKey: ${key})`)
    }
  }
  lines.push("    }")
  lines.push("}")
  return lines
}

function renderEnum(decl: EnumDecl): string[] {
  const lines: string[] = []
  pushDocs(lines, decl.docs, "")
  lines.push(`/// Harn \`${decl.name}\` (${path.posix.basename(decl.source)}).`)
  lines.push(`public enum ${swiftTypeName(decl.name)}: String, Codable, Sendable, Equatable, Hashable {`)
  for (const variant of decl.variants) {
    pushDocs(lines, variant.docs, "    ")
    const caseName = camelCase(variant.raw)
    lines.push(caseName === variant.raw ? `    case ${caseName}` : `    case ${caseName} = "${variant.raw}"`)
  }
  lines.push("}")
  return lines
}

function renderSwift(decls: Decl[], all: Map<string, Decl>, constants: BundleConstant[], harnRef: string): string {
  const lines: string[] = [
    "// GENERATED by scripts/generate-crystallization-bundle-swift.ts from the pinned",
    `// Harn crystallization bundle types (${SOURCE_FILES.join(", ")} @ ${harnRef}).`,
    "// Do not edit by hand. Regenerate with `pnpm run codegen:crystallization-bundle`.",
    "//",
    "// Swift projection of `candidate.json`, the manifest `harn crystallize --bundle`",
    "// writes. Harn writes every non-optional field, so decoding requires each",
    "// one and rejects null; an optional field may be absent or null.",
    "",
    "import Foundation",
    "",
    "/// Harn's `BUNDLE_*` constants: the manifest marker, version, and bundle layout.",
    "public enum CrystallizationBundle {",
  ]
  for (const constant of constants) {
    lines.push(`    public static let ${constant.swiftName}: ${constant.swiftType} = ${constant.literal}`)
  }
  lines.push("}")
  for (const decl of decls) {
    lines.push("")
    lines.push(...(decl.kind === "struct" ? renderStruct(decl, all) : renderEnum(decl)))
  }
  lines.push("")
  return lines.join("\n")
}

function main(): void {
  const checkOnly = process.argv.includes("--check")
  const harnRef = readPinnedHarnRef()
  const sources = SOURCE_FILES.map((file) => ({ file, text: fetchHarnRepoFile(file, harnRef) }))
  if (process.argv.includes("--prefetch")) return

  const all = new Map<string, Decl>()
  for (const { file, text } of sources) {
    for (const [name, decl] of parseDecls(text, file)) {
      if (all.has(name)) fail(`${name} is declared in more than one source file`)
      all.set(name, decl)
    }
  }
  const constants = parseBundleConstants(sources[0].text)
  const fresh = renderSwift(reachable(all), all, constants, harnRef)

  if (checkOnly) {
    const existing = fs.existsSync(DESTINATION) ? fs.readFileSync(DESTINATION, "utf8") : ""
    if (existing !== fresh) {
      process.stderr.write(
        `error: ${DESTINATION_REL} is stale for harn ${harnRef}.\n` +
          "hint: run `pnpm run codegen:crystallization-bundle`, then " +
          "`./scripts/regenerate-crystallization-fixtures.sh` if the schema version moved\n",
      )
      process.exit(1)
    }
    process.stdout.write(`crystallization bundle Swift is in sync (harn ${harnRef})\n`)
    return
  }

  fs.mkdirSync(path.dirname(DESTINATION), { recursive: true })
  fs.writeFileSync(DESTINATION, fresh)
  process.stdout.write(`wrote ${DESTINATION_REL} (harn ${harnRef})\n`)
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  guardSourceFetch(main)
}
