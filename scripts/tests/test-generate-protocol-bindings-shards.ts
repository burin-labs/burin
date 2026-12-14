#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"

import { readFileSync } from "node:fs"

import { shardRustItems } from "../generate-protocol-bindings.ts"
import { assertProtocolMethodParity } from "../lib/protocol-method-parity.ts"

const swiftMethods = `public enum HarnACPAgentMethod: String {
    case initialize = "initialize"
    @available(*, deprecated)
    case sessionStop = "session/stop"
    public static let allCases: [Self] = []
}
public enum HarnACPTransportControlMethod: String {
    case budget = "session/set_budget"
}
`
const rustMethods = `pub const ACP_AGENT_METHODS: &[&str] = &["session/stop", "initialize"];
pub const ACP_TRANSPORT_CONTROL_METHODS: &[&str] = &["session/set_budget"];
`
assert.deepEqual(assertProtocolMethodParity(swiftMethods, rustMethods), [
  { family: "AGENT", methods: 2 },
  { family: "TRANSPORT_CONTROL", methods: 1 },
])
assert.throws(() => assertProtocolMethodParity("", rustMethods), /Swift: no generated/)
assert.throws(() => assertProtocolMethodParity(swiftMethods, ""), /Rust: no generated/)
assert.throws(
  () =>
    assertProtocolMethodParity(
      swiftMethods.replace('    case sessionStop = "session/stop"\n', ""),
      rustMethods,
    ),
  /AGENT: Swift 1, Rust 2; Swift missing \["session\/stop"\]/,
)
assert.throws(
  () => assertProtocolMethodParity(swiftMethods, rustMethods.replace('"session/stop", ', "")),
  /Rust missing \["session\/stop"\]/,
)
assert.throws(
  () =>
    assertProtocolMethodParity(
      swiftMethods.replace(/public enum HarnACPTransportControlMethod[\s\S]*/, ""),
      rustMethods,
    ),
  /TRANSPORT_CONTROL: Swift 0, Rust 1/,
)
assert.throws(
  () => assertProtocolMethodParity(swiftMethods, rustMethods.replace('"session/set_budget"', "")),
  /Rust: empty ACP method family TRANSPORT_CONTROL/,
)
assert.throws(
  () =>
    assertProtocolMethodParity(
      swiftMethods,
      rustMethods.replace('"initialize"', '"initialize", "initialize"'),
    ),
  /Rust: duplicate method in AGENT/,
)
console.log(
  "ACP method parity rejects missing families and methods, empty input and duplicate values",
)

assert.throws(
  () => assertProtocolMethodParity(swiftMethods, rustMethods.replace('"initialize"', '""')),
  /Empty or malformed generated ACP method/,
)
assert.throws(
  () => assertProtocolMethodParity(swiftMethods, rustMethods.replace('"initialize"', "OTHER_METHOD")),
  /Rust: unsupported method table AGENT/,
)

const prefix = Array.from(
  { length: 60 },
  (_, index) => `/// Small item ${index}.\npub struct Small${index};\n`,
).join("")
const longDocumentation = Array.from(
  { length: 1_400 },
  (_, index) => `/// Detail ${index}.\n${index === 700 ? "\n" : ""}`,
).join("")
const source = `${prefix}${longDocumentation}pub struct Large;\n`

const shards = shardRustItems(source, "documented item fixture")
assert.equal(shards.length, 2)
assert.equal(shards.join(""), source)
for (const [index, shard] of shards.entries()) {
  const parsed = spawnSync("rustfmt", ["--emit", "stdout"], {
    input: shard,
    encoding: "utf8",
  })
  assert.equal(
    parsed.status,
    0,
    `Rust shard ${index} is not parser-complete:\n${String(parsed.stderr)}`,
  )
}

console.log("generated Rust shards keep complete documentation with their item")

// Harn's typed session-update projection emits records with no doc comment, so
// a splitter that only breaks at `///` sees the whole run as one oversized item
// and refuses the artifact. Each record here is attribute + declaration with no
// documentation; the shards must still split between them and never inside one.
const undocumented = Array.from(
  { length: 400 },
  (_, index) =>
    `#[derive(Clone, Debug)]\n#[serde(rename_all = "camelCase")]\npub struct Record${index} {\n    pub session_update: String,\n}\n\n`,
).join("")

const undocumentedShards = shardRustItems(undocumented, "undocumented record fixture")
assert.ok(
  undocumentedShards.length > 1,
  "undocumented generated records must shard rather than form one oversized item",
)
assert.equal(undocumentedShards.join(""), undocumented)
for (const [index, shard] of undocumentedShards.entries()) {
  // A boundary sits just before the newline that ends the previous line, so
  // every shard after the first opens with that newline.
  assert.ok(
    shard.replace(/^\n/, "").startsWith("#[derive(Clone, Debug)]"),
    `undocumented shard ${index} must begin at a record's first attribute`,
  )
  const parsed = spawnSync("rustfmt", ["--emit", "stdout"], {
    input: shard,
    encoding: "utf8",
  })
  assert.equal(
    parsed.status,
    0,
    `undocumented Rust shard ${index} is not parser-complete:\n${String(parsed.stderr)}`,
  )
}

// THE CONTRACT THESE ASSERTIONS ARE HELD TO.
//
// `shardRustItems` states it, and #8888 is where it was last set: "the
// documented rule is tried first so an artifact that already shards keeps its
// exact existing split, and only an artifact the strict rule cannot place is
// cut at any column-zero item start. Fail closed if even that leaves one
// semantic item over the repository cap." A split never separates a doc
// comment or an attribute from the declaration beneath it.
//
// The fixture below is an artifact the strict rule cannot place, so the
// assertions on it read the fallback arm, which the contract provides for.
// They are not evidence of behaviour outside it.
//
// The real artifact, not a model of it: the methods section that refused to
// shard and stopped a release, vendored verbatim, because a hand-written
// approximation drifts from the thing that broke and this cannot.
//
// It is kept for that one property and nothing else. It used to be called the
// "candidate" methods, which was true of the release it was cut from and is
// misleading now that a second artifact in this repository carries a
// candidate's CONTRACT. Two files both calling themselves the candidate is how
// a reader checks the wrong one, so this one is named for what it is (bc#9073).
// Its protocol shapes are frozen at the revision it was cut from and say
// nothing about any later runtime.
const unshardableMethods = readFileSync(
  new URL("./fixtures/harn-protocol-unshardable-methods.rs.txt", import.meta.url),
  "utf8",
)

/** How many documentation lines and attributes sit above each declaration. */
function itemOwnership(text: string): string[] {
  const owned: string[] = []
  let prefix = 0
  for (const line of text.split("\n")) {
    if (/^(?:\/\/\/(?: |$)|#\[)/.test(line)) {
      prefix += 1
      continue
    }
    if (/^(?:pub |impl |type |mod |fn |const |static |struct |enum |trait )/.test(line)) {
      owned.push(`${line.trim().slice(0, 60)}::${prefix}`)
    }
    if (line.trim() !== "") {
      prefix = 0
    }
  }
  return owned
}

function countDeclarations(text: string, keyword: string): number {
  return text.split("\n").filter((line) => line.startsWith(keyword)).length
}

const unshardableShards = shardRustItems(unshardableMethods, "harn-protocol.rs methods")

/** The cap counts lines the way the generator does: a trailing newline ends
 * the last line rather than starting an empty one. */
function shardLineCount(text: string): number {
  return text.endsWith("\n") ? text.split("\n").length - 1 : text.split("\n").length
}

// The section that refused must now split, and every piece must fit.
assert.ok(unshardableShards.length > 1, "the candidate methods section must shard")
for (const shard of unshardableShards) {
  assert.ok(
    shardLineCount(shard) <= 1_500,
    `a candidate shard of ${shardLineCount(shard)} lines exceeds the cap`,
  )
}

// Nothing may be lost, duplicated or reordered on the way through.
assert.equal(
  unshardableShards.join(""),
  unshardableMethods,
  "shards must reassemble byte-identically",
)
for (const keyword of ["pub struct", "pub enum", "pub const"]) {
  assert.equal(
    unshardableShards.reduce((total, shard) => total + countDeclarations(shard, keyword), 0),
    countDeclarations(unshardableMethods, keyword),
    `${keyword} declarations must survive sharding`,
  )
}

// A boundary landing between a declaration and the documentation or attributes
// above it steals them, and both halves still parse, so nothing else here
// would notice. This counts what each declaration owns, before and after.
assert.deepEqual(
  unshardableShards.flatMap((shard) => itemOwnership(shard)),
  itemOwnership(unshardableMethods),
  "sharding moved documentation or attributes off the declaration that owns them",
)

for (const [index, shard] of unshardableShards.entries()) {
  const parsed = spawnSync("rustfmt", ["--emit", "stdout"], {
    input: shard,
    encoding: "utf8",
  })
  assert.equal(
    parsed.status,
    0,
    `candidate shard ${index} is not parser-complete:\n${String(parsed.stderr)}`,
  )
}

console.log("generated Rust shards split undocumented records at their attributes")
