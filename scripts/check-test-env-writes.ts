/**
 * Refuse a bare process-environment write in Rust test code (bc#8914).
 *
 * The rule is the owner's, not this script's. `EnvGuard` in the TUI's util
 * crate serializes environment-mutating tests and restores what they declare,
 * and its own documentation says why a raw write next to a guard is not the
 * same thing: it is restored only because someone remembered to list the same
 * key in the guard, and nothing checks that they agree. Going through the
 * guard's own setter makes the declaration load-bearing, because an undeclared
 * key panics instead of leaking past the end of the test.
 *
 * What this refuses is the write, never the value. A comment reasoning that
 * parallel writes are benign because every caller writes the same constant was
 * true of its own six callers and false of the rest of the binary, and cost a
 * day: the key it wrote was a step of provider-catalog precedence, so a
 * sibling that needed it clear resolved against the wrong catalog.
 *
 * Holding a guard nearby does not satisfy this check, deliberately. An empty
 * `EnvGuard::new(&[])` still takes the lock, so a degrade that keeps the guard
 * and writes bare looks correct, passes, and proves nothing. The check is
 * satisfied by the write going through the guard, not by a guard being in
 * scope.
 *
 * Non-test writes are out of scope by design. Production code writing the
 * process environment is the same shared-mutable-state class and is owned by
 * bc#8870, whose fix is the driver carrying that state typed rather than a
 * guard at the call site. Two gates arguing over one line is worse than one.
 *
 * One invariant holds the whole check together: every decision about Rust
 * comes from a Rust parse. The file is parsed once with the tree-sitter Rust
 * grammar, and regions, attributes, calls and identities are read off that
 * tree. Nine review findings on the hand-written scanner that came before
 * this were all the same defect wearing a different hat - a brace, a quote,
 * a comment marker or an attribute argument that a pattern did not expect -
 * and the ninth was the one that said to stop patching (#8959).
 *
 * The grammar is vendored as WebAssembly under `scripts/vendor/`, with its
 * source package, version and digest recorded beside it, so the check needs
 * no network and no build step and its own test verifies the digest.
 *
 * A file that does not parse is refused by name, path and line. That is the
 * same rule the unterminated-literal refusal encoded before, generalised:
 * rustc would reject the file, this check cannot describe it, and a count
 * printed over it would measure nothing. The census prints the refusal count
 * beside the totals so a real zero is distinguishable from an unread file.
 *
 * Why it only ever showed up on an eight-core runner: libtest runs every test
 * in one process with a thread count that defaults to the host's cores, so
 * whether one test's write lands inside another's window is decided by the
 * machine. Sixteen hid three of these; eight surfaced them on the first trial.
 */
import fs from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

// Vendored, not a dependency. The CI job that runs this check installs
// nothing: it checks out, fetches Harn and runs `npm run ...` against a tree
// with no node_modules, so a bare specifier resolves nowhere and the check
// dies before reading a file. See scripts/vendor/web-tree-sitter/provenance.json.
import { Language, Parser } from "./vendor/web-tree-sitter/tree-sitter.js"

function flag(name: string, fallback: string): string {
  const index = process.argv.indexOf(name)
  return index >= 0 && process.argv[index + 1] !== undefined ? process.argv[index + 1] : fallback
}

// The scan root and the baseline are arguments so the check can be run against
// a fixture tree. A gate with no positive control is indistinguishable from a
// gate that refuses everything, and the only honest way to prove this one
// admits what it should is to hand it a tree where the answer is known.
const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const scanRoot = path.resolve(flag("--root", repoRoot))
const baselinePath = path.resolve(
  flag("--baseline", path.join(repoRoot, "scripts", "config", "test-env-write-baseline.json")),
)
const crateRoot = path.join(scanRoot, "crates")

/**
 * The one module that must write bare: it is the guard, so it has nothing to
 * go through. Its own tests also seed a value before the guard exists in order
 * to prove the guard puts it back, which is a write this rule cannot express.
 */
const OWNER_ALLOWLIST = new Set(["crates/burin-tui/util/src/test_env.rs"])


type Truth = "true" | "false" | "unknown"

/**
 * The comma-separated arguments of a `not(...)`, `all(...)` or `any(...)`,
 * or undefined when this predicate is a leaf.
 *
 * Split at depth zero so a nested predicate stays one argument.
 */
function cfgArguments(predicate: string): { name: string; parts: string[] } | undefined {
  const source = predicate.trim()
  const call = /^([A-Za-z_][A-Za-z0-9_]*)\s*\(/.exec(source)
  if (!call || !source.endsWith(")")) {
    return undefined
  }
  const inner = source.slice(call[0].length, source.length - 1)
  const parts: string[] = []
  let depth = 0
  let start = 0
  for (let scan = 0; scan < inner.length; scan += 1) {
    const character = inner[scan]
    if (character === "(") {
      depth += 1
    } else if (character === ")") {
      depth -= 1
    } else if (character === "," && depth === 0) {
      parts.push(inner.slice(start, scan))
      start = scan + 1
    }
  }
  parts.push(inner.slice(start))
  return { name: call[1], parts }
}

/** How compilable a predicate is, so two evaluations can be compared. */
const TRUTH_RANK: Record<Truth, number> = { false: 0, unknown: 1, true: 2 }

function evaluateCfg(predicate: string, testIs: boolean): Truth {
  const call = cfgArguments(predicate)
  if (call) {
    const evaluated = call.parts.map(part => evaluateCfg(part, testIs))
    if (call.name === "not") {
      const only = evaluated[0] ?? "unknown"
      return only === "true" ? "false" : only === "false" ? "true" : "unknown"
    }
    if (call.name === "all") {
      if (evaluated.includes("false")) {
        return "false"
      }
      return evaluated.includes("unknown") ? "unknown" : "true"
    }
    if (call.name === "any") {
      if (evaluated.includes("true")) {
        return "true"
      }
      return evaluated.includes("unknown") ? "unknown" : "false"
    }
    return "unknown"
  }
  if (predicate.trim() === "test") {
    return testIs ? "true" : "false"
  }
  return "unknown"
}

/** The `cfg(...)` predicate inside an attribute's brackets, or undefined. */
function cfgPredicate(attribute: string): string | undefined {
  const open = /^\s*cfg\s*\(/.exec(attribute)
  if (!open) {
    return undefined
  }
  let depth = 0
  const from = open[0].length - 1
  for (let scan = from; scan < attribute.length; scan += 1) {
    if (attribute[scan] === "(") {
      depth += 1
    } else if (attribute[scan] === ")") {
      depth -= 1
      if (depth === 0) {
        return attribute.slice(from + 1, scan)
      }
    }
  }
  return undefined
}

/**
 * A path whose final segment is `test`, optionally followed by arguments.
 *
 * `#[tokio::test(flavor = "current_thread")]` is a test attribute and was not
 * recognised, because the pattern allowed only an empty tail. An attribute
 * macro may take an argument list, and the list is balanced, so it is matched
 * the way every other balanced construct in this file is rather than with a
 * pattern that tries to describe its contents.
 */
/**
 * A path whose final segment is exactly `test`.
 *
 * Not "ends in test": `#[contest]` and `#[mytest]` are ordinary attribute
 * macros, and treating them as test attributes turned production code into
 * test code, which fails this gate on a file it has no business touching.
 *
 * A leading `::` is accepted for the same reason it is on the write path: it
 * names the crate root, and rustc accepts `#[::core::prelude::v1::test]` as
 * readily as `#[test]`.
 */
const TEST_PATH = /^\s*(?:::\s*)?(?:[A-Za-z0-9_]+\s*::\s*)*test\s*/

function isTestAttribute(attribute: string): boolean {
  const path = TEST_PATH.exec(attribute)
  if (!path) {
    return false
  }
  const tail = attribute.slice(path[0].length)
  if (tail.trim() === "") {
    return true
  }
  if (tail[0] !== "(") {
    return false
  }
  let depth = 0
  for (let scan = 0; scan < tail.length; scan += 1) {
    if (tail[scan] === "(") {
      depth += 1
    } else if (tail[scan] === ")") {
      depth -= 1
      if (depth === 0) {
        return tail.slice(scan + 1).trim() === ""
      }
    }
  }
  return false
}


type Finding = {
  id: string
  file: string
  item: string
  call: string
  line: number
}

type BaselineEntry = {
  file: string
  item: string
  call: string
  occurrences: number
}

function rustFiles(dir: string, found: string[] = []): string[] {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.name === "target" || entry.name === "node_modules" || entry.name.startsWith(".")) {
      continue
    }
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      rustFiles(full, found)
    } else if (entry.name.endsWith(".rs")) {
      found.push(full)
    }
  }
  return found
}

/** A whole file of tests, by the conventions this repository already uses. */
function isTestFile(relative: string): boolean {
  const base = path.basename(relative)
  const namedAsTests =
    relative.includes("/tests/") ||
    base.endsWith("_tests.rs") ||
    base === "tests.rs" ||
    base.startsWith("test_") ||
    base === "test_env.rs"
  // Everything else is decided per region rather than per file, by the
  // attributes in the source: a `#[cfg(test)]` module or a bare `#[test]`
  // function is test code, and the production code around it is not. That is
  // what a name list cannot do, and why the reviewer's raw write in a
  // `tests.rs` read clean: the hazard is in the source, not in the filename.
  return namedAsTests
}

/**
 * Lines inside a `#[cfg(test)]` module, for a source file that is mostly
 * production code. The braces counted here are code braces only, because the
 * lines handed in are masked: a `}` in a string, a char literal, a raw string
 * or a comment is a space by the time it gets here. Counting raw characters
 * ended a module at the first `"}"` in it and every write below that read as
 * no write at all.
 */
type Refusal = { file: string; kind: string; line: number }

const refusals: Refusal[] = []


/**
 * The vendored Rust grammar, and the parser built from it.
 *
 * Loaded from `scripts/vendor/` rather than from a package directory, so the
 * artifact the check parses with is the one recorded in `provenance.json`
 * next to it, digest included. No network, no build step, no node-gyp.
 */
const GRAMMAR_PATH = path.join(repoRoot, "scripts", "vendor", "tree-sitter-rust", "tree-sitter-rust.wasm")

type Node = {
  type: string
  text: string
  startIndex: number
  endIndex: number
  startPosition: { row: number; column: number }
  hasError: boolean
  isMissing: boolean
  children: Node[]
  namedChildren: Node[]
  parent: Node | null
  nextNamedSibling: Node | null
  previousNamedSibling: Node | null
  childForFieldName(name: string): Node | null
}

async function buildParser(): Promise<Parser> {
  await Parser.init()
  const parser = new Parser()
  parser.setLanguage(await Language.load(GRAMMAR_PATH))
  return parser
}

function walk(node: Node, visit: (node: Node) => void): void {
  visit(node)
  for (const child of node.children) {
    walk(child as Node, visit)
  }
}

/** The first node the parser could not read, for the refusal message. */
function firstParseError(root: Node): Node | undefined {
  let found: Node | undefined
  walk(root, node => {
    if (!found && (node.type === "ERROR" || node.isMissing)) {
      found = node
    }
  })
  return found
}

/**
 * The item an attribute annotates.
 *
 * An outer attribute annotates its next sibling; an inner attribute
 * (`#![cfg(test)]`) annotates the item that contains it. This is what the
 * scanner before could not do: it walked to the next brace, so
 * `#[cfg(test)] const ONLY: &str = "x";` swallowed the production function
 * after it, because a constant has no braces to stop at.
 */
function annotatedItem(attribute: Node): Node | undefined {
  if (attribute.text.startsWith("#!")) {
    return attribute.parent ?? undefined
  }
  let sibling = attribute.nextNamedSibling
  while (sibling && sibling.type === "attribute_item") {
    sibling = sibling.nextNamedSibling
  }
  return sibling ?? undefined
}

/** The attribute's content, without the `#[` and `]` the grammar keeps. */
function attributeBody(attribute: Node): string {
  const inner = attribute.namedChildren.find(child => child.type === "attribute")
  return inner ? inner.text : attribute.text.replace(/^#!?\[/, "").replace(/\]$/, "")
}

/**
 * Is this item present in a TEST build?
 *
 * Only a gate this reader can DECIDE removes an item, and only when it decides
 * against the test build. `#[cfg(not(test))]` is that case: rustc leaves the
 * item out of the test binary, so an import under it binds nothing, and
 * reading it as a binding reported a call that the test build resolves to a
 * different function entirely.
 *
 * Every other gate keeps the item ACTIVE. A feature, a target, a `cfg_attr`,
 * an `all(...)` this reader cannot settle: all of them stay. The two errors
 * are not symmetric. Keeping an item that is absent can only report a write
 * that is not there; dropping one that is present hides a write, and this gate
 * must not fail in that direction.
 *
 * No new cfg vocabulary is introduced for this. `evaluateCfg` already owns
 * what a predicate means, and it answers `unknown` rather than `false` for
 * everything it cannot settle, which is exactly the bias above.
 */
function activeInTestBuild(node: Node): boolean {
  for (
    let sibling: Node | null = node.previousNamedSibling;
    sibling && sibling.type === "attribute_item";
    sibling = sibling.previousNamedSibling
  ) {
    const predicate = cfgPredicate(attributeBody(sibling))
    if (predicate !== undefined && evaluateCfg(predicate, true) === "false") {
      return false
    }
  }
  return true
}

/** Does this attribute open a test region? */
function opensTestRegion(attribute: string): boolean {
  const predicate = cfgPredicate(attribute)
  if (predicate !== undefined) {
    // Test code is where turning `test` on makes the predicate MORE
    // compilable. Evaluate it twice, once with `test` and once without, and
    // compare: if the test build can compile what the non-test build cannot,
    // `test` is what puts this code in the binary, and that is what test code
    // means here.
    //
    // The rule used to be the one-sided "what a non-test build refuses to
    // compile", which read `any(test, feature = "fixture")` as not-test,
    // because a non-test build with that feature on does compile it. A test
    // build compiles it unconditionally, so a bare write in it is a write in
    // test code, and the gate accepted it (#8946 round 15).
    //
    // Comparing rather than asking one side also keeps every case the
    // one-sided rule got right, without a list of special cases. `all(test, X)`
    // is test unless X is decidably false, `not(test)` is production because
    // the test build is the side that refuses it, `feature = "x"` alone is
    // production because `test` changes nothing about it, and
    // `any(not(test), feature = "x")` is production for the same reason: what
    // can put it in a test binary is the feature, not the test flag.
    return TRUTH_RANK[evaluateCfg(predicate, true)] > TRUTH_RANK[evaluateCfg(predicate, false)]
  }
  return isTestAttribute(attribute)
}

// `::std::env::set_var` is the same call as `std::env::set_var`: a leading
// `::` names the crate root rather than a module in scope, and rustc accepts
// both spellings of this path. Skipping the absolute one made the gate report
// zero writes for a file that has one.
//
// A path spelled out at the call is only one of the ways to reach these two
// functions. The others come through a `use` declaration and are resolved per
// file by `envImports` below, because a bare `set_var(...)` cannot be judged
// from its own text.
const WRITE_PATH = /^(?:::)?(?:std::)?env::(set_var|remove_var)$/

const WRITE_NAMES = new Set(["set_var", "remove_var"])

/** The module path, with the spellings rustc treats as the same one removed. */
function normalizeModulePath(path: string): string {
  return path.replace(/\s+/g, "").replace(/^::/, "").replace(/^std::/, "")
}

type UseLeaf = { path: string; alias: string | undefined; wildcard: boolean }

/** Flatten one `use` tree into its leaves, carrying the prefix and any rename. */
function useLeaves(node: Node, prefix: string, alias: string | undefined): UseLeaf[] {
  switch (node.type) {
    case "use_as_clause": {
      const inner = node.childForFieldName("path")
      const renamed = node.childForFieldName("alias")?.text
      return inner ? useLeaves(inner, prefix, renamed) : []
    }
    case "scoped_use_list": {
      const head = node.childForFieldName("path")?.text ?? ""
      const list = node.childForFieldName("list")
      const next = prefix + head + "::"
      return list ? list.namedChildren.flatMap(child => useLeaves(child, next, undefined)) : []
    }
    case "use_list":
      return node.namedChildren.flatMap(child => useLeaves(child, prefix, alias))
    case "use_wildcard": {
      const head = node.namedChildren[0]?.text ?? ""
      return [{ path: prefix + head, alias: undefined, wildcard: true }]
    }
    default: {
      const text = node.text
      // `use std::env::{self as e}` names the MODULE, not an item in it. The
      // leaf reads as `std::env::self`, and a reader that keeps that spelling
      // matches neither a function nor the module, so the alias binds to
      // nothing and `e::set_var(...)` is missed entirely.
      if (text === "self") {
        return [{ path: prefix.replace(/::$/, ""), alias, wildcard: false }]
      }
      return [{ path: prefix + text, alias, wildcard: false }]
    }
  }
}

/**
 * A name bound in one scope, with the span that scope covers.
 *
 * Kind `write` is an import of one of the two functions, `module` is a
 * renamed `std::env`, and `local` is a function defined in the file. A local
 * carries no write: it is recorded so that an inner import and an outer
 * definition of the same name can be told apart by which one encloses the
 * call.
 */
/**
 * Whether this item belongs to an impl or a trait rather than to a scope.
 *
 * AN ASSOCIATED ITEM DOES NOT BIND ITS BARE NAME. `impl Thing { fn set_var }`
 * is reached as `Thing::set_var` or as a method call; a bare `set_var(..)` in
 * another method of the same impl is still whatever the file imported. The
 * two bodies look alike to the scope reader, because a `declaration_list` is
 * a module body and an impl body both, so recording the method as a local
 * covered the whole impl and silenced an imported write inside it. That is
 * the shape this file keeps finding, and rustc compiles the fixture, which is
 * the proof the call resolves to the import.
 */
function associatedItem(node: Node): boolean {
  const owner = node.parent
  if (!owner || owner.type !== "declaration_list") {
    return false
  }
  const kind = owner.parent?.type
  return kind === "impl_item" || kind === "trait_item"
}

/** The item kinds whose name can qualify a call as a type rather than a module. */
const TYPE_ITEMS = new Set([
  "struct_item",
  "enum_item",
  "union_item",
  "trait_item",
  "type_item",
])

type Binding = {
  name: string
  kind: "write" | "module" | "local"
  written?: string
  start: number
  end: number
  /**
   * True for a name a `use ...::*` brought in.
   *
   * A glob is the weakest way a name can be bound. Rust lets an item and a
   * glob import of the same name coexist in one scope and the item wins,
   * which is why a file can define `fn set_var` beside `use std::env::*;`
   * and compile. Span alone cannot tell those two apart, because they cover
   * the same scope, so the strength has to be carried.
   */
  glob: boolean
}

/**
 * The span a declaration is visible in: its nearest enclosing lexical block.
 *
 * Every brace that can hold a declaration is one, not only a module body. An
 * import written inside a test function is the ordinary spelling for a test
 * that needs one name, and stopping the climb at `mod_item` put that import
 * on the whole file. It then lost to any narrower binding and, where the file
 * had none, covered a span the call sites outside the test also sat in. Both
 * halves are wrong in the same direction: the import did not resolve at its
 * own call, and the check reported nothing for a file that writes.
 *
 * `block` is a function body or a bare block, `declaration_list` is the body
 * of a module or an impl. The first one above the declaration is its scope,
 * and the file is the scope of anything written at the top level.
 */
const SCOPE_BODIES = new Set(["block", "declaration_list"])

function scopeOf(node: Node, root: Node): { start: number; end: number } {
  for (let current: Node | null = node.parent; current; current = current.parent) {
    if (SCOPE_BODIES.has(current.type)) {
      return { start: current.startIndex, end: current.endIndex }
    }
  }
  return { start: root.startIndex, end: root.endIndex }
}

/**
 * Every name in this file that could make a bare call one of these two writes.
 *
 * Resolving the declarations is what makes a bare call readable at all. A
 * bare `set_var(...)` is indistinguishable from any local function of that
 * name on its text alone, and matching it textually would report every such
 * helper.
 *
 * Scope is the half a file-wide map gets wrong. rustc refuses an import and a
 * definition of one name in the SAME scope, but a module can import a name
 * the file defines, and then the two calls mean different functions. So each
 * binding carries the span it is visible in and the innermost one wins, the
 * way name resolution works.
 */
/** Whether two nodes are the same node, by the span they occupy. */
function sameNode(a: Node, b: Node): boolean {
  return a.startIndex === b.startIndex && a.endIndex === b.endIndex && a.type === b.type
}

/**
 * Every name a pattern BINDS, which is not every name it contains.
 *
 * A pattern mentions two kinds of name and only one of them is a binding.
 * `Some(set_var)` names a variant and binds a value; `Enum::set_var` names a
 * variant and binds nothing at all; `Thing { set_var: renamed }` names a field
 * and binds the rename. Collecting every identifier bound the wrong half:
 * a qualified path or a field name of the right spelling shadowed the import
 * and silenced a real write, and a shorthand field, which is a node type of
 * its own rather than an identifier, was not collected at all and so did not
 * shadow when it should have.
 *
 * A guard is not part of the pattern either. It is an expression, and reading
 * its names as bindings makes every name a guard compares into a shadow.
 */
/** Answers whether `name` resolves to a constant at `offset`. */
type ConstantLookup = (name: string, offset: number) => boolean

/**
 * Where each constant this file declares is VISIBLE.
 *
 * A pattern is where a constant stops looking like a binding. `set_var => ...`
 * binds when `set_var` is a fresh name and MATCHES AGAINST THE VALUE when it
 * resolves to a constant, and rustc decides which by resolving the name. The
 * spelling does not decide it: a lowercase constant is legal, only lint-warned.
 * Treating the constant as a binding shadows the import and drops a real
 * write, which is the one direction this gate must not fail in.
 *
 * Visibility is a SPAN, not a name. An item is visible throughout the scope
 * that declares it -- above its own declaration as well as below, unlike a
 * `let` -- and inside every scope nested in it. It is not visible in a sibling
 * scope. Collecting the names file-wide instead made a constant declared in
 * one function suppress a pattern binding in another, which reported that
 * function's legal call as a bare write.
 */
function constantResolver(root: Node): ConstantLookup {
  const scopes = new Map<string, { start: number; end: number }[]>()
  walk(root, node => {
    if (
      (node.type === "const_item" || node.type === "static_item") &&
      activeInTestBuild(node)
    ) {
      const name = node.childForFieldName("name")
      if (name) {
        const visible = scopes.get(name.text)
        if (visible) {
          visible.push(scopeOf(node, root))
        } else {
          scopes.set(name.text, [scopeOf(node, root)])
        }
      }
    }
  })
  return (name, offset) =>
    (scopes.get(name) ?? []).some(scope => offset >= scope.start && offset < scope.end)
}

/**
 * The names a REFUTABLE pattern binds: a match arm, an `if let`, a `while let`.
 *
 * A bare identifier in one of these positions is a binding unless the constant
 * resolver proves it a constant, which is the same answer the nested positions
 * already gave. It used to be answered as never a binding, on the reasoning
 * that over-reporting is the safe direction, but that rejected legal code:
 * `if let set_var = pick()` introduces a local and rustc compiles it, warning
 * only that the pattern is irrefutable.
 *
 * This reads like it trades a spurious write for a missed one, and it does
 * not. For an imported constant of this name to hide a write, the file would
 * have to import the environment function under the SAME name, and that is
 * E0252: it does not compile. The only route left is a constant that is itself
 * a pointer to the environment function, and such a call is invisible here in
 * every pattern position and with no pattern at all, measured identical before
 * and after this rule changed. `const_alias.rs` holds it. So the exposure is
 * the alias, which was already open, not the pattern.
 *
 * An irrefutable pattern -- `let`, `for`, a parameter -- cannot be a constant
 * pattern at all, so it is not routed here.
 */
function refutableBindingNames(pattern: Node, isConstant: ConstantLookup): string[] {
  let inner = pattern
  if (inner.type === "match_pattern") {
    const condition = inner.childForFieldName("condition")
    const first = inner.children.find(
      child => child !== null && !(condition && sameNode(child as Node, condition)),
    )
    if (first) {
      inner = first as Node
    }
  }
  return bindingNames(inner, isConstant)
}

function bindingNames(node: Node, isConstant: ConstantLookup): string[] {
  switch (node.type) {
    case "identifier":
    case "shorthand_field_identifier":
      // A constant is matched against, never bound.
      return isConstant(node.text, node.startIndex) ? [] : [node.text]
    // A path segment, a field name and a type name all name something the
    // pattern is matching against rather than something it introduces.
    case "scoped_identifier":
    case "field_identifier":
    case "type_identifier":
      return []
    case "field_pattern": {
      const pattern = node.childForFieldName("pattern")
      if (pattern) {
        return bindingNames(pattern, isConstant)
      }
      const name = node.childForFieldName("name")
      if (
        !name ||
        name.type !== "shorthand_field_identifier" ||
        isConstant(name.text, name.startIndex)
      ) {
        return []
      }
      return [name.text]
    }
    default: {
      // The `type` of a tuple-struct or struct pattern, and the `condition` of
      // a match pattern, are the two children that are not sub-patterns.
      const excluded = [node.childForFieldName("type"), node.childForFieldName("condition")]
        .filter((child): child is Node => child !== null)
      const names: string[] = []
      for (const child of node.children) {
        if (excluded.some(other => sameNode(child as Node, other))) {
          continue
        }
        names.push(...bindingNames(child as Node, isConstant))
      }
      return names
    }
  }
}

/** The body a pattern bound in an `if let` or `while let` condition is visible in. */
function conditionScopeOf(node: Node, root: Node): { start: number; end: number } {
  for (let current: Node | null = node.parent; current; current = current.parent) {
    if (current.type === "if_expression" || current.type === "while_expression") {
      const body = current.childForFieldName("consequence") ?? current.childForFieldName("body")
      if (body) {
        return { start: body.startIndex, end: body.endIndex }
      }
    }
  }
  return scopeOf(node, root)
}

/**
 * The body a parameter is visible in.
 *
 * A parameter belongs to the thing it parameterises, not to whatever block
 * encloses the signature, and a closure's parameters do not reach the code
 * around it.
 */
function bodyScopeOf(node: Node, root: Node): { start: number; end: number } {
  for (let current: Node | null = node.parent; current; current = current.parent) {
    if (current.type === "function_item" || current.type === "closure_expression") {
      const body = current.childForFieldName("body")
      if (body) {
        return { start: body.startIndex, end: body.endIndex }
      }
    }
  }
  return scopeOf(node, root)
}

function envBindings(root: Node): Binding[] {
  const bindings: Binding[] = []
  const isConstant = constantResolver(root)
  walk(root, node => {
    // A VALUE OF THAT NAME IS NOT THE FUNCTION. A closure, a parameter or a
    // rebinding shadows an imported name exactly as an item does, and rustc
    // compiles all of them, so reporting the call was refusing legal code.
    //
    // These do not scope like an import. An import binds across its whole
    // scope; a `let` binds from where it is written to the end of the block,
    // so a call ABOVE it still means the imported function. Taking the whole
    // block here would silence that call, turning an over-report into an
    // under-report, which is the worse of the two for this gate.
    if (node.type === "parameter") {
      const pattern = node.childForFieldName("pattern")
      if (pattern) {
        const scope = bodyScopeOf(node, root)
        for (const name of bindingNames(pattern, isConstant)) {
          bindings.push({ name, kind: "local", glob: false, ...scope })
        }
      }
      return
    }
    if (node.type === "let_declaration") {
      const pattern = node.childForFieldName("pattern")
      if (pattern) {
        const enclosing = scopeOf(node, root)
        const scope = { start: node.endIndex, end: enclosing.end }
        const value = node.childForFieldName("value")
        // A rebinding of the function itself is still the function. Only the
        // written path is followed: a value arriving any other way is a value
        // this reader cannot classify, and the shape table carries that as a
        // named blind spot rather than as a quiet answer.
        // Matched on the path with whitespace removed, the way the call site
        // reads a callee. `std :: env :: set_var` is the same path to rustc,
        // and matching the raw text refused it, so the rebinding recorded no
        // write and the call went unreported. That is the silent direction.
        const spelled = pattern.type === "identifier" && value
          ? WRITE_PATH.exec(value.text.replace(/\s+/g, ""))
          : null
        for (const name of bindingNames(pattern, isConstant)) {
          bindings.push(
            spelled
              ? { name, kind: "write", written: spelled[1], glob: false, ...scope }
              : { name, kind: "local", glob: false, ...scope },
          )
        }
      }
      return
    }
    // AN ARM INCLUDES ITS GUARD. The guard runs with the arm's bindings in
    // scope, so scoping them to the arm's body alone left a call in a guard
    // resolving to whatever the file bound, which for an imported name meant
    // reporting a write that rustc reads as the arm's own binding.
    if (node.type === "match_arm") {
      const pattern = node.childForFieldName("pattern")
      if (pattern) {
        for (const name of refutableBindingNames(pattern, isConstant)) {
          bindings.push({
            name,
            kind: "local",
            glob: false,
            start: node.startIndex,
            end: node.endIndex,
          })
        }
      }
      return
    }
    // `if let` and `while let` bind into the body they guard. Neither was
    // recorded at all, so a name bound there was still resolved to the import
    // and its call reported, on code rustc compiles.
    if (node.type === "let_condition") {
      const pattern = node.childForFieldName("pattern")
      if (pattern) {
        const scope = conditionScopeOf(node, root)
        for (const name of refutableBindingNames(pattern, isConstant)) {
          bindings.push({ name, kind: "local", glob: false, ...scope })
        }
      }
      return
    }
    if (node.type === "for_expression") {
      const pattern = node.childForFieldName("pattern")
      const body = node.childForFieldName("body")
      if (pattern && body) {
        for (const name of bindingNames(pattern, isConstant)) {
          bindings.push({
            name,
            kind: "local",
            glob: false,
            start: body.startIndex,
            end: body.endIndex,
          })
        }
      }
      return
    }
    if (node.type === "function_item") {
      if (!activeInTestBuild(node) || associatedItem(node)) {
        return
      }
      const name = node.childForFieldName("name")?.text
      if (name) {
        bindings.push({ name, kind: "local", glob: false, ...scopeOf(node, root) })
      }
      return
    }
    // A TYPE THIS FILE DECLARES IS WHAT MAKES `Thing::set_var` READABLE.
    // The qualifier of a call is either a module path or a type, and the
    // invariant in `writtenName` reports anything it cannot place. Without
    // the type declarations it could not place `Thing::set_var(&thing, ..)`,
    // an inherent method, and would have reported it. Recording them is what
    // lets that return be a proof rather than a guess.
    if (TYPE_ITEMS.has(node.type)) {
      if (!activeInTestBuild(node) || associatedItem(node)) {
        return
      }
      const name = node.childForFieldName("name")?.text
      if (name) {
        bindings.push({ name, kind: "local", glob: false, ...scopeOf(node, root) })
      }
      return
    }
    if (node.type !== "use_declaration") {
      return
    }
    if (!activeInTestBuild(node)) {
      return
    }
    const argument = node.childForFieldName("argument")
    if (!argument) {
      return
    }
    const scope = scopeOf(node, root)
    for (const leaf of useLeaves(argument, "", undefined)) {
      const normalized = normalizeModulePath(leaf.path)
      if (leaf.wildcard) {
        // `use std::env::*` brings both names in under their own spelling.
        if (normalized === "env") {
          for (const name of WRITE_NAMES) {
            bindings.push({ name, kind: "write", written: name, glob: true, ...scope })
          }
        }
        continue
      }
      const cut = normalized.lastIndexOf("::")
      const head = cut === -1 ? "" : normalized.slice(0, cut)
      const tail = cut === -1 ? normalized : normalized.slice(cut + 2)
      if (head === "env" && WRITE_NAMES.has(tail)) {
        bindings.push({ name: leaf.alias ?? tail, kind: "write", written: tail, glob: false, ...scope })
        continue
      }
      // AN EXPLICIT IMPORT OF ANOTHER FUNCTION OF THIS NAME SHADOWS THE GLOB.
      // `use other::set_var;` beside `use std::env::*;` is legal, and rustc
      // calls `other`'s. Recording only the env imports left the glob as the
      // one binding of that name, so every call of the helper read as a write.
      // The binding must exist for the glob tie-break to have anything to lose
      // to; it is the target that decides, not the spelling.
      const bound = leaf.alias ?? tail
      if (WRITE_NAMES.has(bound)) {
        // AN IMPORT IS ONLY A HELPER IF THIS READER CAN PROVE IT ONE.
        // A module in this file may re-export the environment function under
        // any name, and `use bridge::set_var` then IS the write. The chain is
        // followed where it can be; where it leaves the file it is reported,
        // because trusting an unreadable import is how a real write goes
        // silent and that is the direction this gate must not fail in.
        const module = head ? moduleAtPath(node, head, root) : undefined
        const target = module ? importTargetIn(module, tail, root, new Set()) : "unknown"
        if (target === "local") {
          bindings.push({ name: bound, kind: "local", glob: false, ...scope })
        } else {
          bindings.push({
            name: bound,
            kind: "write",
            written: WRITE_NAMES.has(tail) ? tail : bound,
            glob: false,
            ...scope,
          })
        }
        continue
      }
      // `use std::env as e;` makes `e::set_var(...)` the same call. Only a
      // rename needs recording: the unrenamed spelling is `env::set_var`,
      // which the path pattern above already reads.
      if (normalized === "env" && leaf.alias !== undefined) {
        bindings.push({ name: leaf.alias, kind: "module", glob: false, ...scope })
      }
    }
  })
  return bindings
}

/**
 * The binding this name resolves to at this offset.
 *
 * Innermost first, the way name resolution works. At the same scope an
 * explicit binding beats a glob, which is Rust's own rule rather than a
 * tie-break invented here: a glob only fills a name nothing else binds. A
 * resolver that took whichever equal-span binding it met first read a file
 * that rustc accepts, a local helper beside `use std::env::*;`, as a write at
 * every call of the helper.
 */
function resolve(bindings: Binding[], name: string, offset: number): Binding | undefined {
  let best: Binding | undefined
  for (const binding of bindings) {
    if (binding.name !== name || offset < binding.start || offset >= binding.end) {
      continue
    }
    if (!best) {
      best = binding
      continue
    }
    const span = binding.end - binding.start
    const bestSpan = best.end - best.start
    if (span < bestSpan) {
      best = binding
      continue
    }
    if (span === bestSpan && best.glob && !binding.glob) {
      best = binding
    }
  }
  return best
}

/** The body of the module declared directly in this one by this name. */
function childModule(body: Node, name: string): Node | undefined {
  for (const child of body.namedChildren) {
    if (child.type !== "mod_item" || !activeInTestBuild(child)) {
      continue
    }
    if (child.childForFieldName("name")?.text === name) {
      return child.childForFieldName("body") ?? undefined
    }
  }
  return undefined
}

/** The module body a node is written in, or the file itself. */
function enclosingModuleBody(node: Node, root: Node): Node {
  for (let current: Node | null = node.parent; current; current = current.parent) {
    if (current.type === "mod_item") {
      return current.childForFieldName("body") ?? root
    }
  }
  return root
}

/** The module body one step out from this one. */
function outerModuleBody(body: Node, root: Node): Node | undefined {
  if (body.startIndex === root.startIndex && body.endIndex === root.endIndex) {
    return undefined
  }
  const owner = body.parent
  return owner ? enclosingModuleBody(owner, root) : root
}

/**
 * The body of the module a `use` path names, walked segment by segment.
 *
 * Collapsing the path to its last segment and searching the whole file for a
 * module of that name is wrong wherever two modules share a name. With a
 * `bridge` at the file root and another inside `outer`, `use
 * outer::bridge::set_var` found whichever came first in the file, so an
 * import of the environment function could be read against an unrelated
 * helper module and print nothing.
 *
 * The first segment is looked for in the module the import is written in and
 * then outward, which is how a name declared in this file is reached. Every
 * later segment must be declared directly in the module the one before it
 * named. `crate`, `self` and `super` pick the starting module outright.
 */
function moduleAtPath(from: Node, path: string, root: Node): Node | undefined {
  const segments = path.split("::").filter(segment => segment.length > 0)
  if (segments.length === 0) {
    return undefined
  }
  let index = 1
  let current: Node | undefined
  const first = segments[0]
  if (first === "crate") {
    current = root
  } else if (first === "self") {
    current = enclosingModuleBody(from, root)
  } else if (first === "super") {
    current = outerModuleBody(enclosingModuleBody(from, root), root)
  } else {
    for (
      let scope: Node | undefined = enclosingModuleBody(from, root);
      scope;
      scope = outerModuleBody(scope, root)
    ) {
      const child = childModule(scope, first)
      if (child) {
        current = child
        break
      }
    }
  }
  for (; current && index < segments.length; index += 1) {
    current = childModule(current, segments[index])
  }
  return current
}

/** What importing this name out of a module gets you. */
type ImportTarget = "write" | "local" | "unknown"

/**
 * Follow a `use` through the modules THIS FILE declares.
 *
 * `mod bridge { pub use std::env::set_var; }` then `use bridge::set_var;` is
 * the environment function wearing a local name, and reading it as a helper
 * printed zero writes for a file that writes. A re-export is a rename, not a
 * different function.
 *
 * The answer is deliberately three-valued. `unknown` is not `local`: the
 * caller reports it. An import this reader cannot follow may be a bridge like
 * the one above, so trusting it is how a real write goes silent, and that is
 * the one direction this gate must not fail in.
 */
function importTargetIn(
  body: Node,
  name: string,
  root: Node,
  seen: Set<string>,
): ImportTarget {
  let answer: ImportTarget | undefined
  let declaresItem = false
  walk(body, node => {
    if (answer !== undefined || !activeInTestBuild(node)) {
      return
    }
    if (
      node.type === "function_item" ||
      node.type === "const_item" ||
      node.type === "static_item"
    ) {
      if (node.childForFieldName("name")?.text === name) {
        declaresItem = true
      }
      return
    }
    if (node.type !== "use_declaration") {
      return
    }
    const argument = node.childForFieldName("argument")
    if (!argument) {
      return
    }
    for (const leaf of useLeaves(argument, "", undefined)) {
      const normalized = normalizeModulePath(leaf.path)
      if (leaf.wildcard) {
        if (normalized === "env" && WRITE_NAMES.has(name)) {
          answer = "write"
        }
        continue
      }
      const cut = normalized.lastIndexOf("::")
      const head = cut === -1 ? "" : normalized.slice(0, cut)
      const tail = cut === -1 ? normalized : normalized.slice(cut + 2)
      if ((leaf.alias ?? tail) !== name) {
        continue
      }
      if (head === "env") {
        answer = "write"
        return
      }
      // The chain is followed by the same lexical path the import spells,
      // and the cycle guard keys on the module reached rather than on its
      // name, so two modules sharing a name cannot stand in for each other.
      const nested = head ? moduleAtPath(node, head, root) : undefined
      const visited = nested ? `${nested.startIndex}:${nested.endIndex}` : ""
      if (nested && !seen.has(visited)) {
        seen.add(visited)
        const chained = importTargetIn(nested, tail, root, seen)
        if (chained !== "unknown") {
          answer = chained
          return
        }
      }
      answer = "unknown"
      return
    }
  })
  if (answer !== undefined) {
    return answer
  }
  return declaresItem ? "local" : "unknown"
}

type Span = { start: number; end: number }

/**
 * The span of every module in the file, the file itself first.
 *
 * `self::` and `super::` are resolved against modules, not against whatever
 * scope the call happens to sit in. A `use` written inside a function body is
 * not reachable as `self::name`, and an impl block is not a module even
 * though its body is a declaration list like a module's, so the spans are
 * taken from `mod_item` rather than from the scope a binding recorded.
 */
function moduleSpans(root: Node): Span[] {
  const spans: Span[] = [{ start: root.startIndex, end: root.endIndex }]
  walk(root, node => {
    if (node.type === "mod_item") {
      const body = node.childForFieldName("body")
      if (body) {
        spans.push({ start: body.startIndex, end: body.endIndex })
      }
    }
  })
  return spans
}

/** The file's own module span, which is what `crate::` names here. */
function rootModule(spans: Span[]): Span {
  let widest = spans[0]
  for (const span of spans) {
    if (span.end - span.start > widest.end - widest.start) {
      widest = span
    }
  }
  return widest
}

/** The innermost module containing this offset. */
function innermostModule(spans: Span[], offset: number): Span | undefined {
  let best: Span | undefined
  for (const span of spans) {
    if (offset < span.start || offset >= span.end) {
      continue
    }
    if (!best || span.end - span.start < best.end - best.start) {
      best = span
    }
  }
  return best
}

/** The module immediately enclosing this one, which is what one `super` means. */
function enclosingModule(spans: Span[], inner: Span): Span | undefined {
  let best: Span | undefined
  for (const span of spans) {
    if (span.start > inner.start || span.end < inner.end) {
      continue
    }
    if (span.start === inner.start && span.end === inner.end) {
      continue
    }
    if (!best || span.end - span.start < best.end - best.start) {
      best = span
    }
  }
  return best
}

/** The binding for this name declared in exactly this module, ignoring narrower scopes. */
function resolveInModule(bindings: Binding[], name: string, span: Span): Binding | undefined {
  let best: Binding | undefined
  for (const binding of bindings) {
    if (binding.name !== name || binding.start !== span.start || binding.end !== span.end) {
      continue
    }
    if (!best || (best.glob && !binding.glob)) {
      best = binding
    }
  }
  return best
}

/**
 * The module a `self::`/`super::` prefix names, or undefined for any other
 * qualifier.
 *
 * Only a prefix made entirely of those segments is answered. `crate::` and a
 * named module path are somebody else's question, and answering them by
 * guessing would put a silent zero back where this file keeps finding them.
 */
function prefixedModule(head: string, spans: Span[], offset: number): Span | undefined {
  const segments = head.split("::")
  let current = innermostModule(spans, offset)
  if (!current) {
    return undefined
  }
  for (let index = 0; index < segments.length; index += 1) {
    const segment = segments[index]
    if (segment === "self") {
      if (index !== 0) {
        return undefined
      }
      continue
    }
    if (segment === "crate") {
      // `crate::` names the crate root. This checker reads one file, so the
      // root it can answer against is that file's own. Where the file is not
      // the crate root the lookup finds nothing, and the invariant below
      // sends that to report rather than to silence.
      if (index !== 0) {
        return undefined
      }
      current = rootModule(spans)
      continue
    }
    if (segment !== "super") {
      return undefined
    }
    current = enclosingModule(spans, current)
    if (!current) {
      return undefined
    }
  }
  return current
}

/** Which of the two functions this callee names, or undefined for anything else. */
function writtenName(
  callee: string,
  bindings: Binding[],
  spans: Span[],
  offset: number,
): string | undefined {
  const spelled = WRITE_PATH.exec(callee)
  if (spelled) {
    return spelled[1]
  }
  const cut = callee.lastIndexOf("::")
  if (cut === -1) {
    const bound = resolve(bindings, callee, offset)
    if (!bound) {
      // A BARE CALL THIS FILE NEVER BOUND IS STILL A CALL TO ONE OF THE TWO
      // NAMES. It cannot compile from nothing, so the name arrived by a route
      // this reader did not follow: a glob of some other module, a prelude, a
      // macro-written import. None of those is a proof that it is a helper,
      // and the invariant spends silence only on proof.
      return WRITE_NAMES.has(callee) ? callee : undefined
    }
    return bound.kind === "write" ? bound.written : undefined
  }
  const head = callee.slice(0, cut)
  const tail = callee.slice(cut + 2)
  if (!WRITE_NAMES.has(tail)) {
    return undefined
  }
  // `self::name` and `super::name` are the same binding the module holds,
  // reached by its path rather than bare. The checker read neither, so a file
  // that imports the write and calls it through its own module reported
  // nothing, which is the silent zero in the direction that matters.
  // THE INVARIANT EVERY RETURN BELOW ANSWERS TO.
  //
  // A call spelled with one of the two names is REPORTED unless this resolver
  // positively proves the name binds to a function declaration in this file.
  // An unhandled path form falls to report, never to silence. Round after
  // round of review found the same defect in the opposite arrangement: a
  // return that meant "I could not read this" was spelled the same as a
  // return that meant "this is a helper", and a real write went quiet. The
  // only thing that buys silence here is a `local` binding.
  const module = prefixedModule(head, spans, offset)
  if (module) {
    return resolveInModule(bindings, tail, module)?.kind === "local" ? undefined : tail
  }
  const qualifier = resolve(bindings, head, offset)
  if (qualifier?.kind === "module") {
    return tail
  }
  return qualifier?.kind === "local" ? undefined : tail
}

/** The nearest enclosing function's name, or file scope. */
function enclosingItem(node: Node): string {
  let current: Node | null = node.parent
  while (current) {
    if (current.type === "function_item") {
      return current.childForFieldName("name")?.text ?? "<anonymous fn>"
    }
    current = current.parent
  }
  return "<file scope>"
}

/**
 * The call as an identity: which write, on which key.
 *
 * The key is the first argument's own node, so a call spread over lines, a
 * key built by a nested call and a comma inside a string are all the
 * parser's problem rather than this file's. Whitespace is normalised so
 * that reformatting cannot retire a banked site and file an identical new
 * one.
 */
function callIdentity(call: Node, kind: string): string {
  const args = call.childForFieldName("arguments")
  const first = args?.namedChildren[0]
  const key = (first?.text ?? "unknown").replace(/\s+/g, " ").trim()
  return `${kind}(${key})`
}

/**
 * Where `mod x;` inside this file looks for `x`.
 *
 * A crate root or a `mod.rs` owns the directory it sits in. Any other file
 * owns the subdirectory named after it, so `a/b.rs` declaring `mod c;` means
 * `a/b/c.rs` and not `a/c.rs`.
 */
function moduleDirectory(relativeFile: string): string {
  const base = path.basename(relativeFile)
  const dir = path.dirname(relativeFile)
  if (base === "mod.rs" || base === "lib.rs" || base === "main.rs") {
    return dir
  }
  return path.join(dir, base.slice(0, -".rs".length))
}

/**
 * The inline `mod` names this declaration sits inside, outermost first.
 *
 * `mod inner { mod helper; }` in `src/lib.rs` is `src/inner/helper.rs`, not
 * `src/helper.rs`: an inline module adds a directory level just as a file
 * does, so resolving without the chain looks in the wrong place.
 */
function inlineModuleChain(declaration: Node): string[] {
  const chain: string[] = []
  let current: Node | null = declaration.parent
  while (current) {
    if (current.type === "mod_item" && current.childForFieldName("body")) {
      const name = current.childForFieldName("name")?.text
      if (name) {
        chain.unshift(name)
      }
    }
    current = current.parent
  }
  return chain
}

/** The file `mod x;` resolves to, or undefined when nothing is there. */
function resolveModule(
  relativeFile: string,
  name: string,
  pathAttribute?: string,
  inlineChain: string[] = [],
): string | undefined {
  const base = path.join(moduleDirectory(relativeFile), ...inlineChain)
  const candidates = pathAttribute !== undefined
    ? [path.join(base, pathAttribute)]
    : [path.join(base, `${name}.rs`), path.join(base, name, "mod.rs")]
  return candidates.find(candidate => fs.existsSync(path.join(scanRoot, candidate)))
}

/** The `#[path = "..."]` an external module declaration carries, if any. */
function pathAttributeOf(declaration: Node): string | undefined {
  let sibling: Node | null = declaration.previousNamedSibling
  while (sibling && sibling.type === "attribute_item") {
    const match = /^\s*path\s*=\s*"([^"]*)"\s*$/.exec(attributeBody(sibling))
    if (match) {
      return match[1]
    }
    sibling = sibling.previousNamedSibling
  }
  return undefined
}

/** An external `mod x;`, and whether it was declared in test scope. */
type ModuleEdge = { target: string; test: boolean }

function scan(parser: Parser): Finding[] {
  // A write is a finding when it is in test code, and a file can be test code
  // for a reason that is not written anywhere in it: `#[cfg(test)] mod helper;`
  // makes the whole of helper.rs test code while helper.rs itself says nothing
  // (#8946 round 14). So the pass below records candidates with the reason
  // this file has for them, collects the module graph, and decides afterwards,
  // once the scope every file inherits is known.
  const candidates: Array<{ finding: Finding; inFileTest: boolean }> = []
  const edges = new Map<string, ModuleEdge[]>()
  const fileIsTest = new Set<string>()
  for (const file of rustFiles(crateRoot)) {
    const relative = path.relative(scanRoot, file)
    if (OWNER_ALLOWLIST.has(relative)) {
      continue
    }
    const contents = fs.readFileSync(file, "utf8")
    const tree = parser.parse(contents)
    const root = tree?.rootNode as Node | undefined
    if (!root || root.hasError) {
      // A file that does not parse is not a file with no writes in it. rustc
      // would refuse it too, and a count printed over it would measure
      // nothing, so it is refused by name, path and line.
      const failure = root ? firstParseError(root) : undefined
      refusals.push({
        file: relative,
        kind: failure?.isMissing ? "missing token" : "parse error",
        line: (failure?.startPosition.row ?? 0) + 1,
      })
      continue
    }

    // Test regions, as item spans rather than brace counts: an attribute
    // annotates one item, and that item's span is exactly where it applies.
    const wholeFileIsTest = isTestFile(relative)
    const regions: Array<{ start: number; end: number }> = []
    if (!wholeFileIsTest) {
      walk(root, node => {
        if (node.type !== "attribute_item") {
          return
        }
        if (!opensTestRegion(attributeBody(node))) {
          return
        }
        const item = annotatedItem(node)
        if (item) {
          regions.push({ start: item.startIndex, end: item.endIndex })
        }
      })
    }
    const inTestCode = (offset: number): boolean =>
      wholeFileIsTest || regions.some(region => offset >= region.start && offset < region.end)
    if (wholeFileIsTest) {
      fileIsTest.add(relative)
    }

    // Every `mod x;` without a body, and the scope it was declared in. The
    // declaration's own `#[cfg(test)]` needs no special case: it opened a
    // region spanning exactly this declaration, so `inTestCode` already
    // answers for it, and so does a declaration nested inside an inline
    // `#[cfg(test)] mod tests { ... }`.
    walk(root, node => {
      if (node.type !== "mod_item" || node.childForFieldName("body")) {
        return
      }
      const name = node.childForFieldName("name")?.text
      if (!name) {
        return
      }
      const target = resolveModule(relative, name, pathAttributeOf(node), inlineModuleChain(node))
      if (target === undefined) {
        // A declaration naming no file on disk. rustc would refuse the crate,
        // so this is a tree the gate is not being asked about rather than a
        // module it failed to follow.
        return
      }
      edges.set(relative, [...(edges.get(relative) ?? []), { target, test: inTestCode(node.startIndex) }])
    })

    const bindings = envBindings(root)
    const spans = moduleSpans(root)
    walk(root, node => {
      if (node.type !== "call_expression") {
        return
      }
      const callee = node.childForFieldName("function")?.text.replace(/\s+/g, "") ?? ""
      const written = writtenName(callee, bindings, spans, node.startIndex)
      if (written === undefined) {
        return
      }
      // Not filtered here any more. Whether this file is test code can depend
      // on a `#[cfg(test)] mod` declaration in a file not yet read, so the
      // decision waits until the whole module graph is known.
      const item = enclosingItem(node)
      const call = callIdentity(node, written)
      candidates.push({
        finding: {
          id: `${relative}::${item}::${call}`,
          file: relative,
          item,
          call,
          line: node.startPosition.row + 1,
        },
        inFileTest: inTestCode(node.startIndex),
      })
    })
  }

  // Carry test scope across module declarations.
  //
  // A file is test code when its own name says so, when a declaration in test
  // scope names it, or when a file that is already test code declares it: a
  // module reachable only from a `#[cfg(test)]` module is compiled for tests
  // whatever its own attributes say.
  //
  // Only a declaration in test scope propagates. The same file reached through
  // an ordinary `mod helper;` stays production, which is the half that stops
  // this from widening the gate into the crate.
  const queue = [...fileIsTest]
  for (const list of edges.values()) {
    for (const edge of list) {
      if (edge.test && !fileIsTest.has(edge.target)) {
        fileIsTest.add(edge.target)
        queue.push(edge.target)
      }
    }
  }
  while (queue.length > 0) {
    const current = queue.shift() as string
    for (const edge of edges.get(current) ?? []) {
      if (fileIsTest.has(edge.target)) {
        continue
      }
      fileIsTest.add(edge.target)
      queue.push(edge.target)
    }
  }

  return candidates
    .filter(candidate => candidate.inFileTest || fileIsTest.has(candidate.finding.file))
    .map(candidate => candidate.finding)
}

function readBaseline(): BaselineEntry[] {
  if (!fs.existsSync(baselinePath)) {
    return []
  }
  const parsed = JSON.parse(fs.readFileSync(baselinePath, "utf8")) as {
    entries?: BaselineEntry[]
  }
  return parsed.entries ?? []
}

function identityOf(entry: BaselineEntry): string {
  return `${entry.file}::${entry.item}::${entry.call}`
}

async function main(): Promise<void> {
  const findings = scan(await buildParser())
  const observed = new Map<string, Finding[]>()
  for (const finding of findings) {
    observed.set(finding.id, [...(observed.get(finding.id) ?? []), finding])
  }

  if (process.argv.includes("--write-baseline")) {
    // Refusals first, and nothing is written. A file the parser could not read
    // contributes no observations, so regenerating over one silently drops
    // every site banked in it: the reviewer's fixture replaced a real entry
    // with `entries: []` and exited 0. Erasing known debt is the one outcome
    // this file exists to prevent, so the unreadable files are named and the
    // baseline is left exactly as it was.
    if (refusals.length > 0) {
      for (const refusal of refusals) {
        process.stderr.write(
          `${refusal.file}:${refusal.line}: Rust ${refusal.kind}; this file could not be parsed, ` +
            "so regenerating would drop whatever is banked in it.\n",
        )
      }
      process.stderr.write(
        `refusing to regenerate ${path.relative(scanRoot, baselinePath)}: ` +
          `${refusals.length} file(s) could not be read, and the baseline is unchanged.\n`,
      )
      process.exitCode = 1
      return
    }
    const entries = [...observed.entries()]
      .map(([, group]) => ({
        file: group[0].file,
        item: group[0].item,
        call: group[0].call,
        occurrences: group.length,
      }))
      .sort((left, right) => identityOf(left).localeCompare(identityOf(right)))
    fs.writeFileSync(
      baselinePath,
      `${JSON.stringify(
        {
          schema: "burin.test-env-write-baseline.v1",
          note:
            "Bare process-environment writes in Rust test code, banked as debt. " +
            "Shrink-only: a new site is refused, and a site that is gone must be " +
            "removed from here. Identity is the file, the enclosing item and the " +
            "call, never a line number, so an edit above a banked site does not " +
            "move it.",
          entries,
        },
        null,
        2,
      )}\n`,
    )
    process.stdout.write(`wrote ${entries.length} banked sites to ${path.relative(scanRoot, baselinePath)}\n`)
    return
  }

  const baseline = new Map(readBaseline().map(entry => [identityOf(entry), entry]))
  const added: Finding[] = []
  const grown: string[] = []
  for (const [id, group] of observed) {
    const banked = baseline.get(id)
    if (!banked) {
      added.push(group[0])
      continue
    }
    if (group.length > banked.occurrences) {
      grown.push(`${id} (${banked.occurrences} banked, ${group.length} now)`)
    }
  }
  const stale = [...baseline.keys()].filter(id => !observed.has(id))

  // The population, printed whether or not anything failed. A gate that prints
  // only its verdict cannot be told apart from a gate that scanned nothing.
  process.stdout.write(
    `test-env-writes: ${findings.length} bare writes across ${observed.size} sites, ` +
      `${baseline.size} banked, ${refusals.length} unreadable\n`,
  )

  // A file the lexer could not read is not a file with no writes in it, and
  // the difference is the whole point of this check. Refuse by name before
  // reporting anything about the rest.
  for (const refusal of refusals) {
    process.stderr.write(
      `${refusal.file}:${refusal.line}: Rust ${refusal.kind}; this file could not be parsed, ` +
        "so no claim is made about the writes in it. Fix the syntax, or if rustc accepts " +
        "the file as written, the vendored grammar is behind and that is the bug.\n",
    )
  }

  if (added.length === 0 && grown.length === 0 && stale.length === 0 && refusals.length === 0) {
    process.stdout.write("test-env-writes: ok\n")
    return
  }

  for (const finding of added) {
    process.stderr.write(
      `${finding.file}:${finding.line}: bare ${finding.call} in test code. Take an ` +
        "EnvGuard declaring the key and write through it, so the declaration is " +
        "load-bearing. A guard merely in scope does not satisfy this.\n",
    )
  }
  for (const entry of grown) {
    process.stderr.write(`${entry}: more bare writes than the baseline banks for this site\n`)
  }
  for (const id of stale) {
    process.stderr.write(`${id}: banked but no longer present; remove it from the baseline\n`)
  }
  process.exitCode = 1
}

await main()
