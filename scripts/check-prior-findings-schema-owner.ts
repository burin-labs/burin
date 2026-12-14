// Keeps cross-surface `burin.*.vN` schema strings from drifting.
//
// These strings name wire contracts between surfaces: a Rust host stamps one
// onto a payload, a Harn pipeline or a TypeScript adapter validates it, and
// they must be equal or the payload is refused. Written down once per surface
// with nothing binding the copies, they are a skew waiting for the first
// change that touches one of them.
//
// Reviews make that easy to hit. A review can run the merge base's binary
// against the head's pipelines, so the copies sit on different commits by
// design. When the prior-findings packet disagreed, the reviewer refused the
// packet before reaching the model, on every open pull request at once, with
// an error naming the repository and pull request and head and never
// mentioning the version that actually differed.
//
// TWO RULES, because the two failures are different.
//
//  1. DRIFT. Every base name DECLARED on more than one surface must declare
//     the same version everywhere. This is the general guard.
//
//  2. OWNERSHIP, for a contract the registry says has been given one owner.
//     Exactly one file may declare it, named in the registry row, and every
//     other surface derives the value from that file instead of writing its
//     own copy. Rule 1 only fires once two copies already disagree, which is
//     one bad merge too late; this refuses the second declaration outright, on
//     any surface, so the disagreement cannot be authored. The Rust host was
//     shown not to need a copy: it keeps `deny_unknown_fields` for the field
//     set, which fails at decode naming the offending field, and leaves the
//     version to the Harn contract that validates the packet's meaning.
//     A recorded host exception instead pins its complete declaration set and
//     checks agreement under rule 1. Producers and version-dispatched native
//     decoders cannot drop the version without losing their wire contract.
//
// WHAT THIS GUARD DOES NOT COVER, stated so nobody reads it as the whole
// story. It sees DECLARATIONS. A great many contracts are written as inline
// literals instead, a Rust `"schema": "burin.x.v1"` inside a JSON object
// against a Harn `return "burin.x.v1"`, and those pairs can skew exactly the
// same way. Counting them here is not possible without redding on the
// deliberately-wrong fixtures below. The artifact-reuse planner
// hashes the SET of literals per commit and compares base
// against head, which answers the occurrence-level question this one cannot.
// Two instruments, two questions; neither subsumes the other.
//
// DECLARATIONS ONLY, never mentions, and never inside a fixture tree. A test
// that feeds a deliberately wrong version is doing its job, and
// `burin.review_findings.v1`/`.v3` and `burin.review_repo_context.v999` exist
// today for exactly that. A guard over every occurrence, or one that read a
// test's fixture text as a producer's declaration, would red on good negative
// fixtures and be turned off.

import { readFileSync } from "node:fs"
import { execFileSync } from "node:child_process"
import { resolve } from "node:path"
import process from "node:process"

function argValue(flag: string): string | undefined {
  const index = process.argv.indexOf(flag)
  return index === -1 ? undefined : process.argv[index + 1]
}

/** Test seam. Normally the repository root; the guard test points it elsewhere. */
const root = resolve(argValue("--root") ?? resolve(import.meta.dirname, ".."))

/**
 * Every `burin.*.vN` contract a Rust host bakes that another surface also
 * owns, and how far each one has been fixed.
 *
 * `owned` means every copy outside `ownerFile` is gone and must not come back:
 * not the Rust one, and not a TypeScript producer's either. `pending` means
 * the Rust declaration is still there and is scheduled for the same three
 * deletions: stop stamping the default, stop re-checking the string, delete
 * the constant.
 *
 * A pending row is not decoration. The guard asserts the Rust declaration it
 * names still exists, so a constant removed without promoting its row fails
 * here rather than leaving a registry that quietly describes a repository
 * that no longer matches it.
 *
 * `exception` records a host producer or decoder that requires the version.
 * Every participating surface declares it so rule 1 measures its agreement;
 * the exact declaration set is guarded against missing and additional copies.
 */
type ContractStatus = "owned" | "retired" | "pending" | "exception"

type Contract = {
  base: string
  status: ContractStatus
  /**
   * The one file allowed to declare an `owned` contract. Every other surface
   * reads the value from here rather than repeating the literal.
   */
  ownerFile?: string
  /** Why a `retired` contract has no version string on any surface. */
  retiredReason?: string
  /** The Rust file that declares it, while a row is still `pending`. */
  rustDeclaration?: string
  /** Where the fix is tracked, for a row that is not finished. */
  issue?: string
  /** Host behavior that requires the version, rather than a redundant default. */
  exceptionReason?: string
  /** Exact declarations allowed for an exception, including every consumer. */
  declarationFiles?: string[]
}

const CONTRACTS: Contract[] = [
  // Done: Rust neither stamps nor re-checks the version.
  {
    base: "burin.review_prior_findings",
    status: "owned",
    ownerFile: "Sources/BurinCore/Resources/pipelines/lib/runtime/review-prior-findings.harn",
  },
  // Done: the headless host no longer re-checks the
  // receipt's version. It still checks what it legitimately resolves, which
  // is that the run executed as a review.
  {
    base: "burin.review_findings",
    status: "owned",
    ownerFile: "Sources/BurinCore/Resources/pipelines/lib/runtime/review-receipt.harn",
  },
  // Owned from the start rather than converged onto: the failure-verdict
  // reader in scripts/lib/review/post.harn imports it from the Harn module
  // that writes the file. Registered so the second copy is
  // refused outright rather than caught once two of them already disagree,
  // which matters more here than elsewhere: this contract is read on the path
  // that runs after the reviewer has already failed, where a refusal would
  // restore the exact silence that path exists to end.
  {
    base: "burin.staged_deliverable",
    status: "owned",
    ownerFile: "Sources/BurinCore/Resources/pipelines/lib/runtime/deliverable-loop.harn",
  },
  // Retired rather than given an owner. The host gathered
  // this document and stamped a version the pipeline compared against its own
  // copy, and refusing a mismatch threw away sections the renderer understood
  // perfectly. The renderer now decides by SHAPE: a document carrying none of
  // its known sections is refused, and one carrying some of them degrades
  // section by section, which is what each section's `available` flag already
  // existed to express. No surface declares the string, so there is nothing
  // to own and nothing to skew.
  {
    base: "burin.review_repo_context",
    status: "retired",
    retiredReason:
      "the renderer validates the document's shape, not a version string, so no surface "
      + "declares one",
  },
  // These hosts use the version to produce or decode a specific wire shape.
  // Keep the exception explicit and guard every participating declaration.
  {
    base: "burin.selector_routes",
    status: "exception",
    rustDeclaration: "crates/burin-tui/util/src/model_catalog_selector_routes.rs",
    exceptionReason: "Rust owns and generates the selector projection, including its wire shape; "
      + "the host must stamp the artifact's version, not a default pipeline input.",
    declarationFiles: [
      "crates/burin-tui/util/src/model_catalog_selector_routes.rs",
      "scripts/lib/selector-routes-projection.mjs",
      "scripts/lib/model-catalog-selector.harn",
    ],
  },
  {
    base: "burin.session_goal_observation",
    status: "exception",
    rustDeclaration: "crates/burin-tui/protocol/src/remote_session.rs",
    exceptionReason: "The native typed_checkpoint decoder branches on this version to decode "
      + "SessionGoalObservation; removing the dispatch would hide goal progress.",
    declarationFiles: [
      "crates/burin-tui/protocol/src/remote_session.rs",
      "Sources/BurinCore/Resources/pipelines/lib/agent/session_goal.harn",
    ],
  },
  {
    base: "burin.llm_provider_attempts",
    status: "exception",
    rustDeclaration: "crates/burin-tui/protocol/src/agent_event.rs",
    exceptionReason: "The native typed_checkpoint decoder branches on this version to decode "
      + "ProviderAttemptsInfo; removing the dispatch would hide provider retry diagnostics.",
    declarationFiles: [
      "crates/burin-tui/protocol/src/agent_event.rs",
      "Sources/BurinCore/Resources/pipelines/lib/runtime/llm-caller.harn",
    ],
  },
  {
    base: "burin.verifier_authority",
    status: "owned",
    ownerFile: "Sources/BurinCore/Resources/pipelines/lib/host/run-trust.harn",
  },
]

type Surface = "rust" | "harn" | "js" | "swift"

/**
 * Every tracked source extension that can DECLARE a schema string, and the
 * surface each belongs to.
 *
 * An extension list is the guard's real census boundary, and a short one is
 * invisible: classifying only `.rs`, `.harn` and `.ts` skipped
 * `scripts/lib/selector-routes-projection.mjs`, a shipped producer that
 * declares `burin.selector_routes.v1`, so a one-sided bump of the Rust copy
 * passed. Extensions absent here are not exempt by
 * judgement; they are unmeasured.
 *
 * Excluded deliberately, with the reason:
 *
 *  - `.json`, `.jsonl`, `.md` carry the strings as DATA or prose, not as a
 *    binding a language evaluates. They are fixtures, registries and docs.
 *  - `.sh` carries no assignment of one today. Verified by searching every
 *    tracked shell script for `NAME="burin.<name>.vN"`; the hits are all
 *    mentions inside other commands. Add `.sh` with a shell grammar the day
 *    one appears.
 */
const SURFACE_BY_EXTENSION: Record<string, Surface> = {
  ".rs": "rust",
  ".harn": "harn",
  ".swift": "swift",
  ".ts": "js",
  ".mts": "js",
  ".cts": "js",
  ".tsx": "js",
  ".js": "js",
  ".mjs": "js",
  ".cjs": "js",
  ".jsx": "js",
}

/**
 * ONE declaration grammar for all three surfaces.
 *
 * Three per-surface patterns were three chances to be narrower than the
 * language. The TypeScript one accepted only `const NAME = "..."`, so a typed
 * `const NAME: string = "..."` or a `let` declared the owned string and walked
 * past the ownership rule. A guard that a rename or a
 * type annotation switches off is not a guard.
 *
 * So: a binding keyword any of the three spell, an identifier of any casing, an
 * optional type annotation up to the `=`, and the literal. `pub`, `export`,
 * `mut` and `static` sit outside the match or are named here; nothing anchors
 * to the start of the line, so a modifier we have not thought of still leaves
 * the binding itself matching.
 */
const DECLARATION = new RegExp(
  String.raw`\b(?:const|let|var|static)\s+(?:mut\s+)?[A-Za-z_][A-Za-z0-9_]*\s*`
    + String.raw`(?::\s*[^=;\n]+?\s*)?=\s*"(burin\.[a-z0-9_]+\.v[0-9]+)"`,
  "g",
)

function surfaceOf(file: string): Surface | undefined {
  const dot = file.lastIndexOf(".")
  return dot === -1 ? undefined : SURFACE_BY_EXTENSION[file.slice(dot)]
}

type Declaration = { base: string; version: string; surface: Surface; file: string; line: number }

/**
 * Trees whose contents are inputs to a test, not declarations by a surface.
 *
 * The ownership rule rejects a second declaration anywhere, so without this a
 * fixture that writes the owned string on purpose — which is how the rule is
 * proven to fail — reads as a real second owner. Keep this list to trees that
 * hold only test material.
 */
const FIXTURE_TREES = [
  "scripts/tests/",
  "Sources/BurinCore/Resources/pipeline-tests/",
]

function trackedFiles(): string[] {
  return execFileSync("git", ["-C", root, "ls-files", "-z"], {
    encoding: "utf8",
    maxBuffer: 256 * 1024 * 1024,
  })
    .split("\0")
    .filter((entry) => entry !== "")
}

function declarations(): Declaration[] {
  const found: Declaration[] = []
  for (const file of trackedFiles()) {
    if (FIXTURE_TREES.some((tree) => file.startsWith(tree))) continue
    const surface = surfaceOf(file)
    if (!surface) continue
    let text: string
    try {
      text = readFileSync(resolve(root, file), "utf8")
    } catch {
      continue
    }
    if (!text.includes("burin.")) continue
    // Formatters can put the value on the next line. Match the whole source
    // so wrapping a declaration cannot hide an owner or a second copy.
    for (const match of text.matchAll(DECLARATION)) {
      const value = match[1]
      const cut = value.lastIndexOf(".")
      found.push({
        base: value.slice(0, cut),
        version: value.slice(cut + 1),
        surface,
        file,
        line: text.slice(0, match.index).split("\n").length,
      })
    }
  }
  return found
}

/**
 * The registry as data, for a consumer that needs the names and versions
 * rather than a pass or fail.
 *
 * Asked for by the artifact-reuse lane: a base-versus-head comparison of
 * schema strings needs to know which contracts exist and what version each
 * currently carries, and grepping a human summary line for that is how the
 * next drift goes unnoticed. The version is READ FROM THE TREE, never from
 * this file, so the registry cannot claim a version the repository does not
 * have.
 */
function report(all: Declaration[]): unknown {
  return {
    schema: "burin.schema_contract_registry.v1",
    contracts: CONTRACTS.map((contract) => {
      const rows = all.filter((row) => row.base === contract.base)
      const versions = [...new Set(rows.map((row) => row.version))].sort()
      return {
        base: contract.base,
        status: contract.status,
        version: versions.length === 1 ? versions[0] : null,
        versions,
        declaredAt: rows.map((row) => ({
          file: row.file,
          line: row.line,
          surface: row.surface,
        })),
        ownerFile: contract.ownerFile ?? null,
        rustDeclaration: contract.rustDeclaration ?? null,
        retiredReason: contract.retiredReason ?? null,
        issue: contract.issue ?? null,
        exceptionReason: contract.exceptionReason ?? null,
        declarationFiles: contract.declarationFiles ?? null,
      }
    }),
  }
}

function main(): void {
  const all = declarations()
  if (process.argv.includes("--json")) {
    console.log(JSON.stringify(report(all), null, 2))
    return
  }
  const byBase = new Map<string, Declaration[]>()
  for (const declaration of all) {
    byBase.set(declaration.base, [...(byBase.get(declaration.base) ?? []), declaration])
  }

  const failures: string[] = []

  // RULE 1, automatic: any name declared on more than one surface must
  // declare one version. This needs no registry and catches const-against-
  // const drift for contracts nobody has classified yet.
  const shared = [...byBase.entries()].filter(
    ([, rows]) => new Set(rows.map((row) => row.surface)).size > 1,
  )
  for (const [base, rows] of shared) {
    if (new Set(rows.map((row) => row.version)).size === 1) continue
    failures.push(
      `${base} is declared at more than one version across surfaces: `
        + rows
          .map((row) => `${row.file}:${row.line} (${row.surface}) ${base}.${row.version}`)
          .join("; "),
    )
  }

  // A measured zero and an unmeasured zero are different answers. The tree has
  // several shared names, so zero means the matcher broke, not that drift
  // became impossible.
  if (shared.length === 0) {
    failures.push(
      "no schema string is declared on more than one surface, so the drift rule now covers "
        + "nothing. The declaration matcher or the tree layout changed rather than the risk "
        + "disappearing.",
    )
  }

  // RULE 2, from the registry: one owner per classified contract.
  for (const contract of CONTRACTS) {
    const rows = byBase.get(contract.base) ?? []
    const inCrates = rows.filter((row) => row.file.startsWith("crates/"))
    if (contract.status === "exception") {
      const expected = contract.declarationFiles ?? []
      if (!contract.exceptionReason || !contract.rustDeclaration
        || !expected.includes(contract.rustDeclaration) || expected.length < 2) {
        failures.push(`${contract.base} has an incomplete host exception.`)
        continue
      }
      const missing = expected.filter((file) => !rows.some((row) => row.file === file))
      const intruders = rows.filter((row) => !expected.includes(row.file))
      const duplicates = expected.flatMap((file) => {
        const count = rows.filter((row) => row.file === file).length
        return count > 1 ? [`${file} (${count} declarations)`] : []
      })
      if (missing.length > 0 || intruders.length > 0 || duplicates.length > 0) {
        failures.push(`${contract.base} exception declarations changed: missing [${missing.join(", ")}]; `
          + `unexpected [${intruders.map((row) => `${row.file}:${row.line}`).join(", ")}]. `
          + `duplicate [${duplicates.join(", ")}]. `
          + `Recorded reason: ${contract.exceptionReason}`)
      }
      continue
    }
    if (contract.status === "owned") {
      if (!contract.ownerFile) {
        failures.push(`${contract.base} is registered as owned with no ownerFile.`)
        continue
      }
      if (!rows.some((row) => row.file === contract.ownerFile)) {
        failures.push(
          `${contract.base} is registered as owned by ${contract.ownerFile} and no declaration `
            + "is there. Either the contract moved and this registry must move with it, or its "
            + "owner was deleted.",
        )
        continue
      }
      const count = rows.filter((row) => row.file === contract.ownerFile).length
      if (count !== 1) {
        failures.push(`${contract.base} owner ${contract.ownerFile} must declare exactly once; `
          + `found ${count} declarations.`)
      }
      const intruders = rows.filter((row) => row.file !== contract.ownerFile)
      if (intruders.length > 0) {
        failures.push(
          `${contract.base} is owned by ${contract.ownerFile} and must be declared nowhere `
            + "else. A second declaration is a copy that can drift: read the value from the "
            + "owner instead of repeating the literal. Offending: "
            + intruders.map((row) => `${row.file}:${row.line} (${row.surface})`).join(", "),
        )
      }
      continue
    }
    if (contract.status === "retired") {
      // A retired contract's whole claim is that the string is gone. If one
      // comes back, the claim is false and the registry is describing a
      // repository that no longer exists.
      if (rows.length > 0) {
        failures.push(
          `${contract.base} is registered as retired and must be declared nowhere. It is `
            + "declared at "
            + rows.map((row) => `${row.file}:${row.line} (${row.surface})`).join(", ")
            + ". Either the retirement was undone, in which case give the contract an owner "
            + `and promote the row, or delete the declaration. Recorded reason: `
            + `${contract.retiredReason ?? "none recorded"}`,
        )
      }
      continue
    }
    // A pending row must still describe the repository. Removing the Rust
    // declaration without promoting the row would leave the registry claiming
    // work is outstanding when it is done, and the next reader would trust it.
    const declaredWhereExpected = inCrates.some(
      (row) => row.file === contract.rustDeclaration,
    )
    if (!declaredWhereExpected) {
      failures.push(
        `${contract.base} is registered as pending with its Rust declaration in `
          + `${contract.rustDeclaration}, and no declaration is there. If the copy was removed, `
          + `promote the row to "owned" (${contract.issue}); if it moved, update the path.`,
      )
    }
  }

  if (failures.length > 0) {
    console.error("Cross-surface schema string check failed:\n")
    for (const failure of failures) console.error(`  - ${failure}\n`)
    console.error("See the header of scripts/check-prior-findings-schema-owner.ts.")
    process.exit(1)
  }

  const owned = CONTRACTS.filter((contract) => contract.status === "owned")
  const retired = CONTRACTS.filter((contract) => contract.status === "retired")
  const pending = CONTRACTS.filter((contract) => contract.status === "pending")
  const exceptions = CONTRACTS.filter((contract) => contract.status === "exception")
  console.log(
    `schema strings: ${all.length} declaration(s); ${shared.length} name(s) shared across `
      + `surfaces and agreeing; ${owned.length} contract(s) with one owner; `
      + `${retired.length} retired; ${exceptions.length} host exceptions; ${pending.length} pending.`,
  )
  for (const contract of exceptions) {
    console.log(`  exception  ${contract.base}  ${contract.exceptionReason}`)
  }
  for (const contract of pending) {
    console.log(`  pending  ${contract.base}  ${contract.rustDeclaration}  ${contract.issue}`)
  }
}

main()
