#!/usr/bin/env -S node --experimental-strip-types --no-warnings
/**
 * Project the candidate runtime's canonical session-update schema into a
 * fixture the protocol drift gate can compile.
 *
 * WHY THIS EXISTS
 *
 * The drift gate's exemption list keeps the PINNED decoder from being asked
 * whether it refuses a frame missing a field the pin treats as optional, which
 * is right: the answer there is about the runtime, not the contract. That left
 * nothing asserting the CANDIDATE refuses them, so the gate measured the pin
 * alone and a candidate that stopped requiring a field would have landed
 * unnoticed (bc#9073).
 *
 * The first answer was a hand copy, and a review was right to refuse it. A
 * hand copy has no provenance a test can check: the required set can change
 * upstream and nothing in the repository notices, because the fixture is
 * whatever somebody pasted. So the fixture is a GENERATED projection with a
 * digest, and the three ways it can go wrong each have a check:
 *
 *  - a hand edit of the fixture: `bodySha256` in the header stops matching the
 *    body, which `test-generate-candidate-session-update-contract.ts` runs
 *    offline on every pull request;
 *  - the candidate changing its required set: `--check` regenerates from the
 *    revision and diffs, which the repin rehearsal runs because it is the job
 *    that has a candidate to check against;
 *  - the fixture being cut from a revision nobody declared: `harnRevision` and
 *    `sourceSha256` name the structural contract it came from, so the rehearsal's diff is
 *    against a stated source rather than an assumed one;
 *  - the pin moving on without it: `pinnedHarn` records the pin the
 *    repository held when the fixture was cut, and the same offline test
 *    refuses the fixture once `.harn-version` names another. Without that read
 *    the fixture could go on projecting a revision the repository is neither
 *    pinned to nor rehearsing toward, with every gate green, until the next
 *    rehearsal happened to look (bc#9090). `scripts/repin-harn.ts` re-cuts it
 *    at the new pin's commit, so a repin does not have to remember to.
 *
 * Offline CI cannot do the second one, and the fixture's header says so rather
 * than leaving a reader to assume the digest proves more than it does.
 *
 * USAGE
 *   generate-candidate-session-update-contract.ts                 (cut at the pinned commit)
 *   generate-candidate-session-update-contract.ts --revision <40-hex>
 *   generate-candidate-session-update-contract.ts --revision <40-hex> --check
 */
import {createHash} from "node:crypto"
import fs from "node:fs"
import path from "node:path"
import {fileURLToPath} from "node:url"

import {fetchHarnRepoFile, guardSourceFetch, readPinnedHarnRef} from "./lib/harn-source-fetch.ts"
import {expectRecord} from "./lib/gh.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")

/** Where the generated fixture lives, relative to the repository root. */
export const CONTRACT_FIXTURE_PATH =
  "crates/burin-tui/protocol/tests/fixtures/candidate_transcript_compacted_contract.rs"

/** The generated manifest that declares the canonical ACP schema source. */
const SOURCE_MANIFEST = "spec/protocol-artifacts/manifest.json"

/** The generated artifact identity for Harn's ACP session-update schema. */
const SESSION_UPDATE_SCHEMA_ARTIFACT = "schemas/acp-session-update.schema.json"

/** The session-update kind this fixture covers. */
const KIND = "transcript_compacted"

/** The lockfile that records which Harn commit the pin resolves to. */
const HARN_LOCK_PATH = "crates/burin-tui/Cargo.lock"

/** The command a refusal tells the reader to run, cutting at the pinned commit. */
export const REGENERATE_COMMAND =
  "node --experimental-strip-types --no-warnings scripts/generate-candidate-session-update-contract.ts"

export function sha256(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex")
}

/**
 * Resolve the canonical schema source from Harn's generated protocol manifest.
 * The manifest is emitted from Harn's SCHEMA_COPIES registry; the source path
 * is therefore selected by the owning registry rather than duplicated here.
 */
export function sessionUpdateSchemaSource(manifestText: string): string {
  const manifest = JSON.parse(manifestText) as {
    schemas?: Array<{protocol?: unknown; artifact?: unknown; source?: unknown}>
  }
  const matches = (manifest.schemas ?? []).filter(
    (entry) => entry.protocol === "acp" && entry.artifact === SESSION_UPDATE_SCHEMA_ARTIFACT,
  )
  if (matches.length !== 1) {
    throw new Error(
      `${SOURCE_MANIFEST} must declare exactly one ACP ${SESSION_UPDATE_SCHEMA_ARTIFACT} source, found ${matches.length}`,
    )
  }
  const source = matches[0].source
  if (
    typeof source !== "string" ||
    source.startsWith("/") ||
    source.split("/").some((part) => part === ".." || part === "")
  ) {
    throw new Error(`${SOURCE_MANIFEST} declares an invalid source path for ${SESSION_UPDATE_SCHEMA_ARTIFACT}`)
  }
  return source
}

/**
 * The schema constraints for one typed update as ordered JSON-pointer rules.
 *
 * Harn's generated Rust validator is projected from this same JSON schema.
 * This consumer fixture projects required/minimum and closed-object rules from the
 * structural source instead of parsing Rust formatting. Unsupported
 * constraints fail closed so a new schema rule cannot disappear from the
 * fixture silently.
 */
export interface SessionUpdateRule {
  path: string[]
  rule: "required" | "minimum" | "additionalProperties"
  minimum?: number
  properties?: string[]
}

const OBJECT_SCHEMA_KEYWORDS = new Set([
  "type",
  "properties",
  "required",
  "additionalProperties",
  "description",
  "title",
])

const VALUE_SCHEMA_KEYWORDS = new Set(["type", "minimum", "const", "description", "title"])

function record(value: unknown, context: string): Record<string, unknown> {
  return expectRecord(value, `${context} must be an object`)
}

export function sessionUpdateRules(schemaText: string, kind = KIND): SessionUpdateRule[] {
  const schema = record(JSON.parse(schemaText), "ACP session-update schema")
  const defs = record(schema.$defs, "ACP session-update schema $defs")
  const extension = record(defs.HarnExtensionUpdate, "HarnExtensionUpdate")
  if (!Array.isArray(extension.oneOf)) throw new Error("HarnExtensionUpdate.oneOf must enumerate the typed payloads")

  const variants = extension.oneOf.map((variant, index) => {
    const variantShape = record(variant, `HarnExtensionUpdate.oneOf[${index}]`)
    for (const keyword of Object.keys(variantShape)) {
      if (!["$ref", "description", "title"].includes(keyword)) {
        throw new Error(`HarnExtensionUpdate.oneOf[${index}].${keyword} is not projected by this contract fixture`)
      }
    }
    const ref = variantShape.$ref
    if (typeof ref !== "string" || !ref.startsWith("#/$defs/")) {
      throw new Error(`HarnExtensionUpdate.oneOf[${index}] must reference a local definition`)
    }
    const name = ref.slice("#/$defs/".length)
    if (!name || name.includes("/")) throw new Error(`invalid session-update definition reference ${ref}`)
    const definition = record(defs[name], `session-update definition ${name}`)
    const properties = record(definition.properties, `${name}.properties`)
    const discriminator = record(properties.sessionUpdate, `${name}.properties.sessionUpdate`).const
    return {name, definition, discriminator}
  })
  const matching = variants.filter((variant) => variant.discriminator === kind)
  if (matching.length !== 1) {
    throw new Error(`HarnExtensionUpdate.oneOf must contain exactly one ${kind} variant, found ${matching.length}`)
  }

  const rules: SessionUpdateRule[] = []
  const visit = (value: unknown, path: string[], context: string): void => {
    const shape = record(value, context)
    const objectShape = shape.type === "object"
    const supportedKeywords = objectShape ? OBJECT_SCHEMA_KEYWORDS : VALUE_SCHEMA_KEYWORDS
    for (const keyword of Object.keys(shape)) {
      if (!supportedKeywords.has(keyword)) {
        throw new Error(`${context}.${keyword} is not projected by this contract fixture`)
      }
    }
    if (!objectShape) {
      if (path.length === 0) throw new Error(`${context} must have type object`)
      if (shape.minimum !== undefined) {
        if (typeof shape.minimum !== "number" || !Number.isSafeInteger(shape.minimum)) {
          throw new Error(`${context}.minimum must be a safe integer`)
        }
        rules.push({path, rule: "minimum", minimum: shape.minimum})
      }
      if (shape.const !== undefined && path[path.length - 1] !== "sessionUpdate") {
        throw new Error(`${context}.const is not projected by this contract fixture`)
      }
      return
    }
    if (shape.additionalProperties !== undefined && typeof shape.additionalProperties !== "boolean") {
      throw new Error(`${context}.additionalProperties must be boolean`)
    }
    const properties = shape.properties === undefined ? {} : record(shape.properties, `${context}.properties`)
    if (shape.additionalProperties === false) {
      rules.push({path, rule: "additionalProperties", properties: Object.keys(properties).sort()})
    }
    const required = shape.required ?? []
    if (!Array.isArray(required) || required.some((name) => typeof name !== "string")) {
      throw new Error(`${context}.required must be a list of property names`)
    }
    const requiredSet = new Set(required as string[])
    if ([...requiredSet].some((name) => !(name in properties))) {
      throw new Error(`${context}.required names a property absent from properties`)
    }
    for (const name of Object.keys(properties).sort()) {
      const fieldPath = [...path, name]
      if (requiredSet.has(name)) rules.push({path: fieldPath, rule: "required"})
      visit(properties[name], fieldPath, `${context}.properties.${name}`)
    }
  }
  const extensionCommon = Object.fromEntries(
    Object.entries(extension).filter(([keyword]) => keyword !== "oneOf"),
  )
  visit(extensionCommon, [], "HarnExtensionUpdate")
  visit(matching[0].definition, [], `session-update ${kind}`)
  if (!rules.some((rule) => rule.rule === "required")) {
    throw new Error(`the ${kind} schema carries no required checks; refusing to write a gate that asserts nothing`)
  }
  return rules
}

function rustPointer(parts: string[]): string {
  return parts.length === 0
    ? ""
    : `/${parts.map((part) => part.replace(/~/g, "~0").replace(/\//g, "~1")).join("/")}`
}

function rustPath(parts: string[]): string {
  return parts.join(".")
}

export function contractBody(rules: SessionUpdateRule[]): string {
  if (!rules.some((rule) => rule.rule === "required")) {
    throw new Error("the schema contract carries no required checks; refusing to write a gate that asserts nothing")
  }
  return rules
    .map((rule) => {
      const pointer = JSON.stringify(rustPointer(rule.path))
      const error = JSON.stringify(`session update ${rustPath(rule.path)} ${rule.rule === "required" ? "is required" : "is below its minimum"}`)
      if (rule.rule === "required") {
        return `    if value.pointer(${pointer}).is_none() {\n        return Err(serde::de::Error::custom(${error}));\n    }`
      }
      if (rule.rule === "additionalProperties") {
        const path = JSON.stringify(rustPointer(rule.path))
        const allowed = JSON.stringify(rule.properties ?? [])
        const error = JSON.stringify(`session update ${rustPath(rule.path) || "root"} has an additional property`)
        return `    if value\n        .pointer(${path})\n        .and_then(Value::as_object)\n        .is_some_and(|object| object.keys().any(|key| !${allowed}.contains(&key.as_str())))\n    {\n        return Err(serde::de::Error::custom(${error}));\n    }`
      }
      return `    if value.pointer(${pointer}).and_then(Value::as_i64).is_some_and(|number| number < ${rule.minimum}) {\n        return Err(serde::de::Error::custom(${error}));\n    }`
    })
    .join("\n")
}

function header(fields: {
  harnRevision: string
  pinnedHarn: string
  sourceSha256: string
  bodySha256: string
}): string {
  return `// GENERATED FILE - DO NOT EDIT.
//
// Regenerate with:
//   scripts/generate-candidate-session-update-contract.ts [--revision <sha>]
// (without --revision it cuts at the commit the Harn pin resolves to)
//
// The \`${KIND}\` required/minimum/closed-object contract projected from Harn's canonical
// ACP session-update schema at the revision below. Its source path comes from
// Harn's generated protocol manifest; Harn generates its Rust validator from
// the same schema. This fixture compiles the candidate's exact schema rules as
// a consumer-side negative/positive contract check.
//
// WHAT THE DIGESTS DO AND DO NOT PROVE.
//
// \`bodySha256\` covers everything below this header. A test checks it on every
// pull request, so a hand edit of these checks reds offline. It says nothing
// about whether the body still matches the candidate.
//
// \`sourceSha256\` covers the ordered required/minimum/closed-object rules projected from
// the schema at \`harnRevision\`. Only a job holding a candidate Harn checkout
// can verify it; ordinary CI has no candidate to compare against. A candidate
// that changes its required set is caught by the repin rehearsal (bc#9073).
//
// \`pinnedHarn\` is the Harn pin the repository held when this was cut. The
// same offline test refuses the fixture once the pin names anything else, so
// a repin re-cuts it rather than leaving it to project a revision nobody is
// pinned to or rehearsing toward (bc#9090).
//
// harnRevision: ${fields.harnRevision}
// pinnedHarn: ${fields.pinnedHarn}
// sourceSha256: ${fields.sourceSha256}
// bodySha256: ${fields.bodySha256}

`
}

export function renderContractFixture(schemaText: string, harnRevision: string, pinnedHarn: string): string {
  const rules = sessionUpdateRules(schemaText, KIND)
  const checks = contractBody(rules)
  const body = `fn candidate_transcript_compacted_contract(value: &Value) -> Result<(), serde_json::Error> {\n${checks}\n    Ok(())\n}\n`
  return header({harnRevision, pinnedHarn, sourceSha256: sha256(JSON.stringify(rules)), bodySha256: sha256(body)}) + body
}

/** The body a fixture carries, and the digests its header claims for it. */
export function readFixture(text: string): {
  body: string
  bodySha256: string
  sourceSha256: string
  harnRevision: string
  pinnedHarn: string
} {
  const marker = "\n\nfn candidate_transcript_compacted_contract"
  const at = text.indexOf(marker)
  if (at === -1) throw new Error("the fixture has no contract function after its header")
  return {
    body: text.slice(at + 2),
    bodySha256: text.match(/^\/\/ bodySha256: ([0-9a-f]{64})$/m)?.[1] ?? "",
    sourceSha256: text.match(/^\/\/ sourceSha256: ([0-9a-f]{64})$/m)?.[1] ?? "",
    harnRevision: text.match(/^\/\/ harnRevision: ([0-9a-f]{40})$/m)?.[1] ?? "",
    pinnedHarn: text.match(/^\/\/ pinnedHarn: (\S+)$/m)?.[1] ?? "",
  }
}

/**
 * The Harn commit the pin resolves to, read from the lockfile.
 *
 * The pin itself is a tag (or an uncommitted source revision), and a tag is
 * not a commit the generator can cut from. Cargo resolved it when the lock
 * was written, and every harn crate must agree on one resolution that names
 * the same ref the pin does. Anything else throws, because cutting from a
 * commit the pin does not name is the drift this exists to stop.
 */
export function lockedHarnCommit(lockText: string, pinnedRef: string): string {
  const sources = new Set<string>()
  for (const match of lockText.matchAll(/^source = "git\+https:\/\/github\.com\/burin-labs\/harn\?(?:tag|rev)=([^#"]+)#([0-9a-f]{40})"$/gm)) {
    sources.add(`${match[1]}#${match[2]}`)
  }
  if (sources.size === 0) throw new Error(`${HARN_LOCK_PATH} records no harn git source to resolve the pin from`)
  if (sources.size > 1) {
    throw new Error(`${HARN_LOCK_PATH} resolves harn to more than one commit (${[...sources].join(", ")}); repin first`)
  }
  const [ref, commit] = [...sources][0].split("#")
  if (ref.toLowerCase() !== pinnedRef.toLowerCase()) {
    throw new Error(`${HARN_LOCK_PATH} resolves harn ${ref}, but the pin is ${pinnedRef}; repin first`)
  }
  return commit
}

export interface PinVerdict {
  ok: boolean
  message: string
}

/**
 * Whether the fixture was cut while the repository held the pin it holds now.
 *
 * The offline half of bc#9090. The digests prove the fixture was not edited by
 * hand; nothing proved it still belonged to the pin. A repin that leaves it
 * alone leaves a projection of a revision nobody is pinned to or rehearsing
 * toward, and every other gate stays green, because the body still matches
 * its own header. This reads the header's pin against the repository's and
 * refuses the difference, naming both and the command that re-cuts it.
 */
export function checkFixturePin(onDisk: string, pinnedRef: string): PinVerdict {
  const committed = readFixture(onDisk)
  const cutFrom = committed.harnRevision || "an unstated revision"
  if (committed.pinnedHarn === pinnedRef) {
    return {
      ok: true,
      message: `${CONTRACT_FIXTURE_PATH} was cut from harn ${cutFrom} under the current pin ${pinnedRef}.`,
    }
  }
  const recorded = committed.pinnedHarn === "" ? "no pin" : `pin ${committed.pinnedHarn}`
  return {
    ok: false,
    message:
      `${CONTRACT_FIXTURE_PATH} was cut from harn ${cutFrom} under ${recorded}, but the repository now pins ` +
      `${pinnedRef}. The fixture projects a revision the repository is neither pinned to nor rehearsing ` +
      `toward. Re-cut it at the pinned commit with \`${REGENERATE_COMMAND}\`, or add ` +
      `\`--revision <candidate sha>\` to cut it from the candidate a rehearsal is checking (bc#9090).`,
  }
}

export interface CheckVerdict {
  ok: boolean
  /** Which comparison decided it: `source`, `body`, or `match`. */
  decidedBy: "source" | "body" | "match"
  message: string
}

/**
 * Whether the committed fixture still states the candidate's contract.
 *
 * COMPARES THE CONTRACT, NOT THE FILE. The first version of this compared the
 * whole rendered fixture, header included, which put `harnRevision` inside the
 * comparison. A revision is not part of the contract: two candidates with an
 * identical supported schema render byte-identical checks and differ only in
 * that line, and the check refused every candidate but the one the fixture
 * happened to be cut from. The hourly rehearsal therefore failed at this step
 * for every new candidate, which is a gate that refuses everything, and a gate
 * that refuses everything looks exactly like a gate that works (bc#9092).
 *
 * So the question is asked of the two digests that do describe the contract.
 * `sourceSha256` covers the candidate's ordered schema rules, and a candidate
 * whose contract changed moves it. `bodySha256` covers the checks the fixture
 * states. `harnRevision` stays in the header as provenance, naming where the
 * committed body came from, and is reported in a refusal rather than deciding
 * one.
 */
export function checkFixture(schemaText: string, revision: string, onDisk: string): CheckVerdict {
  const candidateSource = sha256(JSON.stringify(sessionUpdateRules(schemaText, KIND)))
  const committed = readFixture(onDisk)
  // The pin is not part of the contract either: the rehearsal runs this on a
  // tree repinned to the candidate, and bc#9090's offline read owns the pin.
  const expected = readFixture(renderContractFixture(schemaText, revision, committed.pinnedHarn))
  const cutFrom = committed.harnRevision || "an unstated revision"
  if (committed.sourceSha256 !== candidateSource) {
    return {
      ok: false,
      decidedBy: "source",
      message:
        `${CONTRACT_FIXTURE_PATH} was cut from a different schema contract than harn ${revision} carries. ` +
        `sourceSha256 differs: the fixture claims ${committed.sourceSha256 || "none"}, the candidate's schema is ` +
        `${candidateSource}. The candidate's projected schema rules have changed. Regenerate with --revision ${revision}. ` +
        `(The fixture records harnRevision ${cutFrom}, which is provenance and did not decide this.)`,
    }
  }
  if (committed.body !== expected.body || committed.bodySha256 !== expected.bodySha256) {
    return {
      ok: false,
      decidedBy: "body",
      message:
        `${CONTRACT_FIXTURE_PATH} does not state what harn ${revision}'s schema projects, although the schema rules ` +
        `match. bodySha256 differs: the fixture claims ${committed.bodySha256 || "none"}, the schema renders ` +
        `${expected.bodySha256}. The fixture was edited by hand. Regenerate with --revision ${revision}. ` +
        `(The fixture records harnRevision ${cutFrom}, which is provenance and did not decide this.)`,
    }
  }
  return {
    ok: true,
    decidedBy: "match",
    message:
      `${CONTRACT_FIXTURE_PATH} states harn ${revision}'s ${KIND} schema contract ` +
      `(sourceSha256 ${candidateSource}; cut from ${cutFrom}).`,
  }
}

function main(): void {
  const args = process.argv.slice(2)
  const revisionAt = args.indexOf("--revision")
  const pinnedRef = readPinnedHarnRef()
  const revision =
    revisionAt === -1
      ? lockedHarnCommit(fs.readFileSync(path.join(ROOT_DIR, HARN_LOCK_PATH), "utf8"), pinnedRef)
      : String(args[revisionAt + 1] ?? "").toLowerCase()
  if (!/^[0-9a-f]{40}$/.test(revision)) {
    throw new Error(`--revision needs a full 40-character harn commit, got ${args[revisionAt + 1]}`)
  }
  const destination = path.join(ROOT_DIR, CONTRACT_FIXTURE_PATH)
  const manifest = fetchHarnRepoFile(SOURCE_MANIFEST, revision)
  const schemaPath = sessionUpdateSchemaSource(manifest)
  const schema = fetchHarnRepoFile(schemaPath, revision)
  if (args.includes("--check")) {
    const verdict = checkFixture(schema, revision, fs.readFileSync(destination, "utf8"))
    if (verdict.ok) {
      console.log(verdict.message)
      return
    }
    throw new Error(verdict.message)
  }
  const rendered = renderContractFixture(schema, revision, pinnedRef)
  fs.writeFileSync(destination, rendered)
  console.log(`wrote ${CONTRACT_FIXTURE_PATH} (harn ${revision}, pinned ${pinnedRef})`)
}

if (import.meta.url === `file://${process.argv[1]}`) guardSourceFetch(main)
