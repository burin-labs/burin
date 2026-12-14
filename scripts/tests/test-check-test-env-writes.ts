/**
 * The gate's own controls (bc#8914).
 *
 * Both directions, because a check that refuses everything reads exactly like
 * a check that works, and the failure this gate exists to prevent was found
 * only after a negative control that kept an empty guard passed while proving
 * nothing.
 */
import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const check = path.join(repoRoot, "scripts", "check-test-env-writes.ts")

type Run = { status: number; stdout: string; stderr: string }

function runCheck(root: string, baseline: string, extra: string[] = []): Run {
  const result = spawnSync(
    process.execPath,
    ["--experimental-strip-types", "--no-warnings", check, "--root", root, "--baseline", baseline, ...extra],
    { encoding: "utf8" },
  )
  return { status: result.status ?? -1, stdout: result.stdout, stderr: result.stderr }
}

function fixture(files: Record<string, string>): { root: string; baseline: string } {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "test-env-writes-"))
  for (const [relative, contents] of Object.entries(files)) {
    const full = path.join(root, relative)
    fs.mkdirSync(path.dirname(full), { recursive: true })
    fs.writeFileSync(full, contents)
  }
  return { root, baseline: path.join(root, "baseline.json") }
}

function emptyBaseline(at: string): string {
  fs.writeFileSync(at, JSON.stringify({ schema: "burin.test-env-write-baseline.v1", entries: [] }))
  return at
}

// Positive control. A test that goes through the guard is admitted, and so is
// production code doing whatever it likes with the environment, because the
// production class is bc#8870's and out of scope here.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
pub fn pin(model: &str) {
    std::env::set_var("HARN_LLM_MODEL", model);
}
`,
    "crates/thing/src/tests/guarded.rs": `
#[test]
fn a_guarded_test_writes_through_the_guard() {
    let guard = EnvGuard::new(&["HARN_LLM_MODEL"]);
    guard.set("HARN_LLM_MODEL", "fixture");
    guard.remove("HARN_LLM_MODEL");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 0, `the admitted tree must pass, got: ${run.stderr}`)
  assert.match(run.stdout, /0 bare writes/, "the admitted tree has nothing to report")
  fs.rmSync(root, { recursive: true, force: true })
}

// Negative control. A fresh bare write in a test file is refused by name.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/bare.rs": `
#[test]
fn a_bare_write_is_refused() {
    std::env::set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a fresh bare write must be refused")
  assert.match(run.stderr, /bare.rs:4: bare set_var\(/, `the refusal must name the site, got: ${run.stderr}`)
  fs.rmSync(root, { recursive: true, force: true })
}

// The empty-guard hole, which is the reason this gate is about the write and
// not about whether a guard is nearby. An empty guard still takes the lock, so
// a degrade that keeps one looks correct and proves nothing.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/empty_guard.rs": `
#[test]
fn a_guard_in_scope_does_not_launder_a_bare_write() {
    let _guard = EnvGuard::new(&[]);
    std::env::set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a bare write beside an empty guard must still be refused")
  fs.rmSync(root, { recursive: true, force: true })
}

// A `#[cfg(test)]` module inside a production file is test code, and a write
// above it in the same file is not.
{
  const { root, baseline } = fixture({
    "crates/thing/src/mixed.rs": `
pub fn production_write() {
    std::env::set_var("PRODUCTION_ONLY", "1");
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_write_inside_the_test_module_is_refused() {
        std::env::remove_var("HARN_LLM_MODEL");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a write inside a cfg(test) module must be refused")
  assert.match(run.stderr, /remove_var/, "the refusal names the call it found")
  assert.doesNotMatch(
    run.stderr,
    /PRODUCTION_ONLY/,
    "a production write in the same file is bc#8870's class and out of scope",
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// A call the formatter wrapped keeps the identity of the same call written on
// one line. Without this, `cargo fmt` running after an edit retires a banked
// site and files an identical new one, and the gate reds for a reason that has
// nothing to do with environment writes.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/wrapped.rs": `
#[test]
fn a_wrapped_call_has_the_same_identity() {
    std::env::set_var(
        "BURIN_CREDENTIAL_STORE_PATH",
        some_quite_long_path_expression_that_forced_the_wrap(),
    );
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a wrapped bare write is still a bare write")
  assert.match(
    run.stderr,
    /set_var\("BURIN_CREDENTIAL_STORE_PATH"\)/,
    `the wrapped call must be identified by its key, got: ${run.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// Banking is shrink-only, and identity survives an edit above the site.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/banked.rs": `
#[test]
fn a_banked_site_is_admitted() {
    std::env::set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  assert.equal(runCheck(root, baseline, ["--write-baseline"]).status, 0, "banking must succeed")
  assert.equal(runCheck(root, baseline).status, 0, "a banked site is admitted")

  const banked = path.join(root, "crates/thing/src/tests/banked.rs")
  fs.writeFileSync(
    banked,
    `// A comment inserted above the banked site, which moves its line number.\n${fs.readFileSync(banked, "utf8")}`,
  )
  assert.equal(
    runCheck(root, baseline).status,
    0,
    "an edit above a banked site must not red the gate: identity is not the line",
  )

  fs.appendFileSync(
    banked,
    `
#[test]
fn a_second_site_is_not_banked() {
    std::env::set_var("HARN_LLM_MODEL", "fixture");
}
`,
  )
  assert.equal(runCheck(root, baseline).status, 1, "a new site beside a banked one is refused")

  fs.writeFileSync(banked, "// every site removed\n")
  const stale = runCheck(root, baseline)
  assert.equal(stale.status, 1, "a banked site that is gone must be removed from the baseline")
  assert.match(stale.stderr, /banked but no longer present/, "the refusal says what to do")
  fs.rmSync(root, { recursive: true, force: true })
}

// The reviewer's first probe (bc#8946). Discovery was a filename list, so a
// raw write in a file the list did not name read clean and the census said ok.
{
  const { root, baseline } = fixture({
    "crates/render/src/transcript/tests.rs": `
#[test]
fn a_write_in_a_file_named_tests_is_found() {
    std::env::remove_var("BURIN_TUI_VISIBLE_TURNS");
}
`,
    "crates/render/src/inline.rs": `
pub fn production() {
    std::env::set_var("PRODUCTION_ONLY", "1");
}

#[test]
fn a_bare_test_attribute_with_no_module_is_still_test_code() {
    std::env::set_var("HARN_LLM_MODEL", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a write in a tests.rs must be found")
  assert.match(run.stderr, /transcript\/tests\.rs:4/, `the tests.rs write must be named, got: ${run.stderr}`)
  assert.match(run.stderr, /inline\.rs:8/, "a bare #[test] function is test code even in a src file")
  assert.doesNotMatch(run.stderr, /PRODUCTION_ONLY/, "production code beside it stays out of scope")
  fs.rmSync(root, { recursive: true, force: true })
}

// The reviewer's second probe. Reflowing a banked call must not invent a new
// site: the identity is the call, not its layout, and `cargo fmt` moving a
// key onto its own line once blocked CI with no new write in the tree.
{
  const wrapped = `
#[test]
fn a_banked_call_survives_being_reflowed() {
    std::env::remove_var(
        "BURIN_TUI_VISIBLE_TURNS",
    );
}
`
  const flat = `
#[test]
fn a_banked_call_survives_being_reflowed() {
    std::env::remove_var("BURIN_TUI_VISIBLE_TURNS");
}
`
  const { root, baseline } = fixture({ "crates/thing/src/tests/reflow.rs": wrapped })
  assert.equal(runCheck(root, baseline, ["--write-baseline"]).status, 0, "banking the wrapped call")
  fs.writeFileSync(path.join(root, "crates/thing/src/tests/reflow.rs"), flat)
  const reflowed = runCheck(root, baseline)
  assert.equal(
    reflowed.status,
    0,
    `reflowing a banked call must not be a new site, got: ${reflowed.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// Review round two, all three of one shape: the check's answer must follow
// from what the Rust source means, and the check must run whenever that
// source can change. A spelling, a window and a path filter are each a proxy
// that can be satisfied while the rule is not.

// A compound cfg predicate is test code. The reviewer's helper lived under
// `#[cfg(all(test, unix))]` and mutated the environment while this check
// reported zero writes.
{
  const { root, baseline } = fixture({
    "crates/thing/src/mixed.rs": `
#[cfg(all(test, unix))]
mod tests {
    fn helper_write() {
        std::env::remove_var("COMPOUND_CFG_HELPER");
    }
    #[tokio::test]
    async fn calls_helper() {
        helper_write();
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a compound cfg test module is test code")
  assert.match(run.stderr, /COMPOUND_CFG_HELPER/, `the helper's write must be named, got: ${run.stderr}`)
  fs.rmSync(root, { recursive: true, force: true })
}

// A call longer than any window is still one call. Truncating the input made
// a valid call read as `unclosed`, so reformatting it reported a new write
// and a stale baseline entry with nothing added to the tree.
{
  const nested = Array.from({ length: 22 }, (_, index) => `        nested_expression_${index} +`).join("\n")
  const { root, baseline } = fixture({
    "crates/thing/src/tests/long.rs": `
#[test]
fn long_call() {
    std::env::set_var(
        "LONG_KEY",
${nested}
        final_expression,
    );
}
`,
  })
  assert.equal(runCheck(root, baseline, ["--write-baseline"]).status, 0, "banking the long call")
  fs.writeFileSync(
    path.join(root, "crates/thing/src/tests/long.rs"),
    `
#[test]
fn long_call() {
    std::env::set_var("LONG_KEY", "value");
}
`,
  )
  const reflowed = runCheck(root, baseline)
  assert.equal(
    reflowed.status,
    0,
    `a call longer than any window keeps its identity when reflowed, got: ${reflowed.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// Six review findings shared one cause: the scanner counted raw characters,
// so a brace in a string, a raw string, a comment or a char literal ended a
// test region early and every write below it read as no write. One lexer
// answers all four now, and each of these fixtures is red on a scanner that
// reads raw characters.
for (const [label, noise] of [
  ["a string literal holding a brace", 'const TEXT: &str = "}";'],
  ["a raw string holding a brace", 'const TEXT: &str = r#"} not code "#;'],
  ["a block comment holding a brace", "/* } still inside the module */"],
  ["a char literal holding a brace", "const CLOSE: char = '}';"],
] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
pub fn production() {}

#[cfg(test)]
mod tests {
    ${noise}

    // A helper, deliberately: it carries no attribute of its own, so the
    // only thing making it test code is the module it sits in. That is the
    // reviewer's probe, and the region is the whole answer.
    fn reset_environment() {
        std::env::remove_var("NOISY_KEY");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `${label} must not end the test module: ${run.stdout}${run.stderr}`)
  assert.match(
    run.stderr,
    /remove_var\("NOISY_KEY"\)/,
    `${label}: the write below it must still be found`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// The positive control for the same mechanism: with no noise at all, the
// module still opens and closes where it should, so the lexer did not simply
// widen every region to the end of the file. A write after the module closes
// is production code and is out of scope.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(test)]
mod tests {
    #[test]
    fn inside() {
        std::env::set_var("INSIDE_KEY", "1");
    }
}

pub fn after_the_module() {
    std::env::set_var("OUTSIDE_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "the write inside the module must be found")
  assert.match(run.stderr, /set_var\("INSIDE_KEY"\)/, "the in-module write is a finding")
  assert.doesNotMatch(
    run.stderr,
    /OUTSIDE_KEY/,
    "the region must close at the module's own brace, not run to the end of the file",
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// An identity read through the lexer names the function the call is in, not
// a `fn` that happens to appear inside a raw string above it. This is the
// seventh instance of the class and it moved a real banked row.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/stub.rs": `
#[test]
fn the_real_test() {
    publish(&format!(
        r#"printf '%s' '+fn added() {{}}'
"#,
    ));
    std::env::set_var("STUB_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "the write must be found")
  assert.match(
    run.stderr,
    /set_var\("STUB_KEY"\)/,
    "the call identity must survive the raw string above it",
  )
  const banked = runCheck(root, baseline, ["--write-baseline"])
  assert.equal(banked.status, 0, "banking must succeed")
  const entries = JSON.parse(fs.readFileSync(baseline, "utf8")).entries as { item: string }[]
  assert.deepEqual(
    entries.map(entry => entry.item),
    ["the_real_test"],
    "the enclosing item is the function, never a `fn` inside a raw string",
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// An attribute macro may take an argument list. `#[tokio::test(flavor = ...)]`
// is a test attribute, and a pattern that allowed only an empty tail said it
// was not, so a bare write under it read as no write at all.
for (const [label, attribute] of [
  ["bare test", "#[test]"],
  ["async test macro", "#[tokio::test]"],
  ["async test macro with arguments", '#[tokio::test(flavor = "current_thread")]'],
  ["nested argument list", "#[tokio::test(start_paused = true, flavor = some(inner))]"],
] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
pub fn production() {}

${attribute}
async fn writes_bare() {
    std::env::set_var("ATTRIBUTE_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `${label} must open a test region: ${run.stdout}${run.stderr}`)
  assert.match(run.stderr, /set_var\("ATTRIBUTE_KEY"\)/, `${label}: the write must be found`)
  fs.rmSync(root, { recursive: true, force: true })
}

// An attribute that merely mentions test is not one.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[derive(Debug)]
pub struct TestHarness;

pub fn production() {
    std::env::set_var("PRODUCTION_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 0, `production code stays out of scope: ${run.stdout}${run.stderr}`)
  fs.rmSync(root, { recursive: true, force: true })
}

// A file that does not parse is not a file with no writes in it. rustc would
// refuse it too, and a count printed over it would measure nothing, so each of
// these refuses by name, path and line. The unterminated literals that the
// hand lexer had to special-case are now just syntax the parser rejects.
for (const [kind, body] of [
  ["raw string", 'const T: &str = r###" } " inside ###";'],
  ["string literal", 'const T: &str = "unclosed;'],
  ["block comment", "/* opened and never closed"],
] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(test)]
mod tests {
    ${body}

    fn helper() {
        std::env::set_var("UNREADABLE_KEY", "1");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `an unterminated ${kind} must refuse the file: ${run.stdout}`)
  assert.match(run.stderr, /Rust (parse error|missing token)/, `${kind} must be refused as unparseable`)
  assert.match(run.stderr, /crates\/thing\/src\/lib\.rs:\d+:/, `${kind}: the file and line must be named`)
  assert.match(run.stdout, /1 unreadable/, `${kind}: the count must show the refusal`)
  fs.rmSync(root, { recursive: true, force: true })
}

// The positive control for the same mechanism, because a refusal that fires
// on everything is indistinguishable from one that works: a well-formed file
// carrying all of these tokens closed properly is read, not refused.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(test)]
mod tests {
    const RAW: &str = r###" } " inside "###;
    const TEXT: &str = "closed }";
    /* a closed comment with a } in it */

    fn helper() {
        std::env::set_var("READABLE_KEY", "1");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.match(run.stdout, /0 unreadable/, `a well-formed file must be read: ${run.stdout}`)
  assert.equal(run.status, 1, "and its write is still a finding")
  assert.match(run.stderr, /set_var\("READABLE_KEY"\)/, "the write is found")
  fs.rmSync(root, { recursive: true, force: true })
}

// Lexer conformance, against the Rust reference's token grammar rather than
// against whatever this tree happens to contain. Each case hides a `}` in a
// token the lexer must recognise, so a lexer that misreads the token ends
// the module early and the helper below it disappears. The helper carries no
// attribute of its own, so the region is the whole answer.
//
// This set is the hand lexer's bound. It is the acceptance test for the real
// parser that replaces it, tracked separately.
for (const [label, noise] of [
  ["raw string, 0 hashes", 'const T: &str = r"}";'],
  ["raw string, 1 hash", 'const T: &str = r#"}"#;'],
  // The body carries an internal quote on purpose. Without one, a lexer that
  // fails to recognise the raw string still masks the brace by accident,
  // reading the body as an ordinary string, and the case proves nothing. The
  // odd quote is what lets the brace escape into code on a lexer that got
  // the prefix wrong. 62 hashes was the last width the old 64-byte window
  // could see; 63 was already misread.
  ["raw string, 62 hashes", `const T: &str = r${"#".repeat(62)}"a " } b"${"#".repeat(62)};`],
  ["raw string, 63 hashes", `const T: &str = r${"#".repeat(63)}"a " } b"${"#".repeat(63)};`],
  ["raw string, 64 hashes", `const T: &str = r${"#".repeat(64)}"a " } b"${"#".repeat(64)};`],
  ["raw string, 255 hashes", `const T: &str = r${"#".repeat(255)}"a " } b"${"#".repeat(255)};`],
  ["raw byte string", 'const T: &[u8] = br#"}"#;'],
  ["raw C string", 'const T: &core::ffi::CStr = cr#"}"#;'],
  ["byte string with a brace", 'const T: &[u8] = b"}";'],
  ["escaped quote inside a string", 'const T: &str = "\\" } still inside";'],
  ["nested block comments, three deep", "/* a /* b /* c */ } */ */"],
  ["char literal brace", "const C: char = '}';"],
  ["byte char literal brace", "const B: u8 = b'}';"],
  ["lifetime is not a char literal", "fn borrow<'a>(value: &'a str) -> &'a str { value }"],
] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
pub fn production() {}

#[cfg(test)]
mod tests {
    ${noise}

    fn reset_environment() {
        std::env::remove_var("CONFORMANCE_KEY");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `${label}: the region must survive it: ${run.stdout}${run.stderr}`)
  assert.match(run.stderr, /remove_var\("CONFORMANCE_KEY"\)/, `${label}: the write must be found`)
  fs.rmSync(root, { recursive: true, force: true })
}

// The other side of the same bound. A hash run with no quote after it is not
// a raw string and is not valid Rust either: rustc refuses the file, so the
// parser refuses it too and says so. The hand lexer used to shrug and carry
// on, which is the tolerance that made an unreadable file look like an empty
// one.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(test)]
mod tests {
    fn inside() {
        std::env::set_var("INSIDE_KEY", "1");
    }
}

pub fn after() {
    let _not_a_raw_string = r${"#".repeat(256)};
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a file rustc would refuse must not report a count")
  assert.match(run.stderr, /Rust (parse error|missing token)/, "the refusal must name the parse")
  assert.match(run.stdout, /1 unreadable/, "the census must show the refusal")
  fs.rmSync(root, { recursive: true, force: true })
}

// A call is found at its match offset, not once per line. Two writes on one
// line were reported as one, so banking the first hid the second key for as
// long as it stayed on that line.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/pair.rs": `
#[test]
fn two_on_one_line() {
    std::env::set_var("FIRST_KEY", "1"); std::env::remove_var("SECOND_KEY");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "both writes must be findings")
  assert.match(run.stdout, /2 bare writes across 2 sites/, `both must be counted: ${run.stdout}`)
  assert.match(run.stderr, /set_var\("FIRST_KEY"\)/, "the first write is a finding")
  assert.match(run.stderr, /remove_var\("SECOND_KEY"\)/, "the second write is a finding")

  // Banking one of them leaves the other reported, which is the failure the
  // reviewer described: the line was banked, the second key went quiet.
  const banked = { schema: "burin.test-env-write-baseline.v1", entries: [
    { file: "crates/thing/src/tests/pair.rs", item: "two_on_one_line", call: 'set_var("FIRST_KEY")', occurrences: 1 },
  ] }
  fs.writeFileSync(baseline, JSON.stringify(banked))
  const partial = runCheck(root, baseline)
  assert.equal(partial.status, 1, "the unbanked second write must still fail")
  assert.match(partial.stderr, /remove_var\("SECOND_KEY"\)/, "the second write survives banking the first")
  assert.doesNotMatch(partial.stderr, /FIRST_KEY.*bare/, "the banked write is not re-reported")
  fs.rmSync(root, { recursive: true, force: true })
}

// Three on one line, because two could be a special case of a pair.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/triple.rs": `
#[test]
fn three_on_one_line() {
    std::env::set_var("A_KEY", "1"); std::env::set_var("B_KEY", "2"); std::env::remove_var("C_KEY");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.match(run.stdout, /3 bare writes across 3 sites/, `all three must be counted: ${run.stdout}`)
  for (const key of ["A_KEY", "B_KEY", "C_KEY"]) {
    assert.ok(run.stderr.includes(key), `${key} must be reported`)
  }
  fs.rmSync(root, { recursive: true, force: true })
}

// And the other direction: one call spread over several lines is one finding
// with its key intact, not one per line and not `unclosed`.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/split.rs": `
#[test]
fn one_call_over_many_lines() {
    std::env::set_var(
        "SPLIT_KEY",
        format!("{}-{}", "a", "b"),
    );
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.match(run.stdout, /1 bare writes across 1 sites/, `one call is one finding: ${run.stdout}`)
  assert.match(run.stderr, /set_var\("SPLIT_KEY"\)/, "the key survives the line break")
  fs.rmSync(root, { recursive: true, force: true })
}

// An attribute is a balanced `#[ ... ]` span in the token stream, not a line.
// A multi-line attribute was invisible to the per-line regex, so the module
// under it was never a test region.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[
    cfg(test)
]
mod tests {
    fn helper() {
        std::env::set_var("MULTILINE_KEY", "1");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `a multi-line attribute must open the region: ${run.stdout}${run.stderr}`)
  assert.match(run.stderr, /set_var\("MULTILINE_KEY"\)/, "the write under it must be found")
  fs.rmSync(root, { recursive: true, force: true })
}

// A `cfg` predicate is evaluated, not matched. The word `test` appearing in
// an attribute says nothing on its own: `#[cfg(not(test))]` is the exact
// opposite of test code. Test code is where turning `test` on makes the
// predicate more compilable than leaving it off, so that is the question
// asked, of both sides rather than one.
//
// The `any(test, ...)` row below used to expect `false`, under the one-sided
// rule "test code is what a non-test build refuses to compile". That was
// wrong, and this table asserted it: a non-test build with the feature on does
// compile it, but a test build compiles it unconditionally, so a bare write in
// it is a write that runs in the test binary (#8946 round 15). It is the only
// row the new rule reverses; every other one held unchanged, which is the
// evidence that this is a narrower fix than a new rule usually is.
for (const [predicate, isTestCode] of [
  ["test", true],
  ["all(test, unix)", true],
  ["all(unix, test)", true],
  ["not(test)", false],
  // The reviewer's case. Reversed deliberately, see above.
  ["any(test, feature = \"x\")", true],
  ["any(feature = \"x\", test)", true],
  ["all(test, feature = \"x\")", true],
  // What can put this in a test binary is the feature, not the test flag, so
  // `test` makes it no more compilable and it stays production.
  ["any(not(test), feature = \"x\")", false],
  ["feature = \"test-util\"", false],
  ["feature = \"fixture\"", false],
  // A predicate naming a feature called `test` says nothing about a test
  // build, and must not be read as though it did.
  ["feature = \"test\"", false],
  // Never compiles at all, so it is nobody's test code.
  ["all(test, not(test))", false],
  // Double negation is the plain case again.
  ["not(not(test))", true],
] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(${predicate})]
mod region {
    fn helper() {
        std::env::set_var("PREDICATE_KEY", "1");
    }
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(
    run.status,
    isTestCode ? 1 : 0,
    `#[cfg(${predicate})] must ${isTestCode ? "open" : "not open"} a test region: ${run.stdout}${run.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// The two findings the reviewer staged on the hand-written scanner, kept as
// acceptance cases for the parser that replaced it (#8959).
//
// One: an attribute whose final path segment merely ends in the text `test`
// is an ordinary macro, and treating it as a test attribute turns production
// code into test code, failing this gate on a file it has no business
// touching.
for (const attribute of ["#[contest]", "#[mytest]", "#[my::attest]"] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
${attribute}
pub fn production_hook() {
    std::env::set_var("PRODUCTION_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(
    run.status,
    0,
    `${attribute} is not a test attribute: ${run.stdout}${run.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// Two: `#[cfg(test)]` on an item with no braces applies to that item and
// nothing after it. The scanner before this walked to the next brace, so a
// test-only constant swallowed the production function below it.
for (const [label, item] of [
  ["a constant", 'const TEST_ONLY_MARKER: &str = "test-only";'],
  ["a use", "use std::collections::HashMap;"],
  ["a type alias", "type TestOnly = u8;"],
  ["a static", 'static TEST_ONLY: &str = "x";'],
] as const) {
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(test)]
${item}

pub fn production() {
    std::env::set_var("PRODUCTION_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(
    run.status,
    0,
    `#[cfg(test)] on ${label} must not reach the function after it: ${run.stdout}${run.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// And the same shape in the other direction, so the item rule cannot pass by
// never opening a region: the attribute on a braced item still covers it.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[cfg(test)]
mod tests {
    fn helper() {
        std::env::set_var("INSIDE_KEY", "1");
    }
}

pub fn production() {
    std::env::set_var("PRODUCTION_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "the in-module write is a finding")
  assert.match(run.stderr, /set_var\("INSIDE_KEY"\)/, "the module's write is found")
  assert.doesNotMatch(run.stderr, /PRODUCTION_KEY/, "the function after it is production code")
  fs.rmSync(root, { recursive: true, force: true })
}

// A leading `::` names the crate root. rustc accepts `::std::env::remove_var`
// as readily as `std::env::remove_var`, and the checker read the absolute
// spelling as no write at all, so a real environment mutation in test code
// passed the gate with "0 bare writes across 0 sites".
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[test]
fn absolute_path_write() {
    ::std::env::remove_var("ABSOLUTE_PATH_KEY");
}

#[::core::prelude::v1::test]
fn absolute_attribute_path() {
    ::std::env::set_var("ABSOLUTE_ATTRIBUTE_KEY", "1");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "an absolute-path write is a finding")
  assert.match(run.stdout, /2 bare writes across 2 sites/, "both absolute spellings are counted")
  assert.match(run.stderr, /remove_var\("ABSOLUTE_PATH_KEY"\)/, "the absolute call path is matched")
  assert.match(
    run.stderr,
    /set_var\("ABSOLUTE_ATTRIBUTE_KEY"\)/,
    "an absolute attribute path still marks its function as test code",
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// Regenerating the baseline over a file the parser cannot read used to exit 0
// having replaced the banked entries with an empty list. A file that cannot be
// read contributes no observations, so regeneration silently erased whatever
// was banked in it, which is the one outcome this gate exists to prevent.
{
  const { root, baseline } = fixture({
    // Unterminated: no closing braces, so the parse fails.
    "crates/thing/src/lib.rs": `
#[cfg(test)]
mod tests {
    fn helper() {
        std::env::remove_var("UNREADABLE_KEY");
`,
  })
  const banked = JSON.stringify({
    schema: "burin.test-env-write-baseline.v1",
    entries: [{
      file: "crates/thing/src/lib.rs",
      item: "helper",
      call: 'remove_var("UNREADABLE_KEY")',
      occurrences: 1,
    }],
  })
  fs.writeFileSync(baseline, banked)
  const run = runCheck(root, baseline, ["--write-baseline"])
  assert.equal(run.status, 1, "regeneration over an unreadable file must refuse")
  assert.match(run.stderr, /could not be parsed/, "the unreadable file is named")
  assert.match(run.stderr, /refusing to regenerate/, "and the refusal says what it did not do")
  assert.equal(
    fs.readFileSync(baseline, "utf8"),
    banked,
    "the baseline must be byte-identical after a refused regeneration",
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// The positive control for the refusal above. A guard that refuses everything
// is indistinguishable from one that refuses the right thing, so regeneration
// over a tree the parser can read must still write.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": `
#[test]
fn readable_write() {
    std::env::set_var("READABLE_KEY", "1");
}
`,
  })
  emptyBaseline(baseline)
  const run = runCheck(root, baseline, ["--write-baseline"])
  assert.equal(run.status, 0, "regeneration over a readable tree must succeed")
  const written = JSON.parse(fs.readFileSync(baseline, "utf8")) as {
    entries: { call: string }[]
  }
  assert.deepEqual(
    written.entries.map(entry => entry.call),
    ['set_var("READABLE_KEY")'],
    "the readable site is banked",
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// A file can be test code for a reason written in a different file.
// `#[cfg(test)] mod helper;` compiles the whole of helper.rs for tests while
// helper.rs itself says nothing, and the gate read it as production by
// filename and reported "0 bare writes across 0 sites" for a crate rustc
// accepts. Scope now follows the module graph.
{
  const write = 'std::env::remove_var("EXTERNAL_TEST_MODULE_KEY");'
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": "#[cfg(test)]\nmod helper;\n",
    "crates/thing/src/helper.rs": `pub fn reset() {\n    ${write}\n}\n`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a write in a cfg(test) module file is a finding")
  assert.match(run.stdout, /1 bare writes across 1 sites/, "and is counted once")
  assert.match(run.stderr, /helper\.rs/, "named in the file that holds it")
  fs.rmSync(root, { recursive: true, force: true })
}

// The half that stops the fix widening the gate into the crate. The same file,
// reached through an ordinary declaration, is production and must stay
// unreported: only a declaration in test scope propagates.
{
  const write = 'std::env::remove_var("PRODUCTION_MODULE_KEY");'
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": "mod helper;\n",
    "crates/thing/src/helper.rs": `pub fn reset() {\n    ${write}\n}\n`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 0, "a production module file is not test code")
  assert.match(run.stdout, /0 bare writes across 0 sites/, "and contributes nothing")
  fs.rmSync(root, { recursive: true, force: true })
}

// Scope is inherited, not re-declared. A module reachable only through a
// cfg(test) module is compiled for tests whatever its own attributes say, so
// the chain has to carry, including through the directory form and a
// `#[path]` override.
{
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": "#[cfg(test)]\nmod support;\n",
    // Directory form: support/mod.rs owns the directory it sits in.
    "crates/thing/src/support/mod.rs": "mod deep;\n#[path = \"renamed.rs\"]\nmod aliased;\n",
    "crates/thing/src/support/deep.rs":
      'pub fn a() {\n    std::env::set_var("INHERITED_KEY", "1");\n}\n',
    "crates/thing/src/support/renamed.rs":
      'pub fn b() {\n    std::env::set_var("ALIASED_KEY", "1");\n}\n',
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "inherited test scope still finds writes")
  assert.match(run.stdout, /2 bare writes across 2 sites/, "both inherited modules are reached")
  assert.match(run.stderr, /INHERITED_KEY/, "the plain nested module inherits scope")
  assert.match(run.stderr, /ALIASED_KEY/, "and so does one reached through #[path]")
  fs.rmSync(root, { recursive: true, force: true })
}

// A declaration nested inside an inline test module propagates too: it is in
// test scope for the same reason, and the region logic already says so.
{
  // Not `mod tests`: that path would contain `/tests/`, which the filename
  // rule already treats as test code, and the case would pass without the
  // module graph doing anything at all.
  const { root, baseline } = fixture({
    "crates/thing/src/lib.rs": "#[cfg(test)]\nmod inner {\n    mod helper;\n}\n",
    "crates/thing/src/inner/helper.rs":
      'pub fn c() {\n    std::env::set_var("NESTED_DECLARATION_KEY", "1");\n}\n',
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "a declaration inside an inline test module is in test scope")
  assert.match(run.stderr, /NESTED_DECLARATION_KEY/, "so the file it names is test code")
  fs.rmSync(root, { recursive: true, force: true })
}

// The grammar is vendored, so the artifact the check parses with must be the
// one recorded beside it. A digest nobody verifies is a note, not a control.
{
  const vendorDir = path.join(repoRoot, "scripts", "vendor", "tree-sitter-rust")
  const provenance = JSON.parse(
    fs.readFileSync(path.join(vendorDir, "provenance.json"), "utf8"),
  ) as { sha256: string; bytes: number }
  const wasm = fs.readFileSync(path.join(vendorDir, "tree-sitter-rust.wasm"))
  const digest = createHash("sha256").update(wasm).digest("hex")
  assert.equal(digest, provenance.sha256, "the vendored grammar does not match its recorded digest")
  assert.equal(wasm.byteLength, provenance.bytes, "the vendored grammar's size does not match")
}

// The tree-sitter runtime is vendored for the same reason, and for one more:
// the job that runs this check installs no dependencies at all, so a bare
// `web-tree-sitter` import resolves nowhere there and the check dies before
// reading a file. Assert both halves: the files match their recorded digests,
// and the check reaches the runtime by a path inside the repository rather
// than by a specifier only a populated node_modules can answer.
{
  const vendorDir = path.join(repoRoot, "scripts", "vendor", "web-tree-sitter")
  const provenance = JSON.parse(
    fs.readFileSync(path.join(vendorDir, "provenance.json"), "utf8"),
  ) as { files: Record<string, { sha256: string; bytes: number }> }
  const recorded = Object.keys(provenance.files).sort()
  assert.deepEqual(
    recorded,
    ["LICENSE", "tree-sitter.js", "tree-sitter.wasm", "web-tree-sitter.d.ts"],
    "the runtime's loader, its own wasm, its types and its licence are all recorded",
  )
  for (const [name, expected] of Object.entries(provenance.files)) {
    const bytes = fs.readFileSync(path.join(vendorDir, name))
    assert.equal(
      createHash("sha256").update(bytes).digest("hex"),
      expected.sha256,
      `the vendored ${name} does not match its recorded digest`,
    )
    assert.equal(bytes.byteLength, expected.bytes, `the vendored ${name}'s size does not match`)
  }
  const source = fs.readFileSync(path.join(repoRoot, "scripts", "check-test-env-writes.ts"), "utf8")
  const importLine = source
    .split("\n")
    .find(line => line.startsWith("import ") && line.includes("Parser"))
  assert.ok(importLine, "the check must import the parser")
  assert.match(
    importLine,
    /from "\.\/vendor\/web-tree-sitter\/tree-sitter\.js"/,
    "the check must import the vendored runtime by path, not by bare specifier",
  )
  // The runtime resolves its own wasm as new URL("tree-sitter.wasm",
  // import.meta.url), so the two files have to stay siblings.
  assert.ok(
    fs.existsSync(path.join(vendorDir, "tree-sitter.wasm")),
    "the runtime's wasm must sit beside its loader",
  )
}

// A write reached through a `use` declaration. The gate used to read the
// call's path text only, so an imported `set_var` was a bare name it could
// not tell from a local helper, and it reported the file as having no write
// at all rather than as one it could not read.
//
// All three spellings in one fixture: the plain import, the brace group, and
// the `as` rename. Each must be named at its own line, so a fix that catches
// one shape and misses another cannot pass this.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/imported.rs": `
use std::env::{remove_var, set_var as pin};
use std::env::set_var;

#[test]
fn writes_through_every_imported_spelling() {
    set_var("HARN_LLM_PROVIDER", "fixture");
    pin("HARN_LLM_MODEL", "fixture");
    remove_var("HARN_LLM_MODEL");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `an imported write must be refused, got: ${run.stdout}${run.stderr}`)
  assert.match(run.stderr, /imported.rs:7: bare set_var\(/, run.stderr)
  assert.match(run.stderr, /imported.rs:8: bare set_var\(/, run.stderr)
  assert.match(run.stderr, /imported.rs:9: bare remove_var\(/, run.stderr)
  fs.rmSync(root, { recursive: true, force: true })
}

// A renamed module reaches the same two functions, and the path pattern does
// not read it either: `e::set_var` is not `env::set_var` textually.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/aliased.rs": `
use std::env as e;

#[test]
fn writes_through_a_renamed_module() {
    e::set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `a renamed-module write must be refused, got: ${run.stdout}${run.stderr}`)
  assert.match(run.stderr, /aliased.rs:6: bare set_var\(/, run.stderr)
  fs.rmSync(root, { recursive: true, force: true })
}

// A glob import binds both names too.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/glob.rs": `
use std::env::*;

#[test]
fn writes_through_a_glob_import() {
    set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `a glob-imported write must be refused, got: ${run.stdout}${run.stderr}`)
  assert.match(run.stderr, /glob.rs:6: bare set_var\(/, run.stderr)
  fs.rmSync(root, { recursive: true, force: true })
}

// A glob is the weakest way a name can be bound, and the case above is only
// the half where nothing competes with it. rustc accepts a file that both
// globs `std::env` and defines its own `set_var`, because an item shadows a
// glob import; the two are not the mutually exclusive pair an explicit `use`
// and a definition are. Span alone cannot separate them, since they bind in
// the same scope, so a resolver taking whichever it met first called every
// helper call a write.
//
// This file carries both sides at once, so neither assertion can pass by the
// checker going quiet. `remove_var` is bound by the glob and shadowed by
// nothing, so it must be reported; `set_var` resolves to the local item, so
// it must not.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/shadowing.rs": `
use std::env::*;

fn set_var(key: &str, value: &str) {
    println!("{key}={value}");
}

#[test]
fn local_item_shadows_the_glob() {
    set_var("HARN_LLM_PROVIDER", "LOCAL");
    remove_var("HARN_LLM_PROVIDER");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `the unshadowed glob name must still be a write, got: ${run.stdout}`)
  assert.match(run.stderr, /shadowing.rs:11: bare remove_var\(/, run.stderr)
  assert.match(run.stdout, /1 bare writes? across 1 sites?/, run.stdout)
  assert.doesNotMatch(
    run.stderr,
    /shadowing.rs:10/,
    `a local item shadows the glob, so the helper call is not a write: ${run.stderr}`,
  )
  fs.rmSync(root, { recursive: true, force: true })
}

// THE FALSE-POSITIVE SIDE, and the reason a bare name cannot simply be
// matched textually. Without an import of these functions, a local helper
// called `set_var` is an ordinary function and must not be reported. rustc
// refuses a file that both imports a name and defines it, so the two shapes
// can never be the same file.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/local.rs": `
fn set_var(key: &str, value: &str) {
    println!("{key}={value}");
}

#[test]
fn a_local_helper_of_the_same_name_is_not_a_write() {
    set_var("HARN_LLM_PROVIDER", "fixture");
    remove_var("HARN_LLM_MODEL");
}

fn remove_var(key: &str) {
    println!("{key}");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 0, `a local helper must not be reported, got: ${run.stderr}`)
  assert.match(run.stdout, /0 bare writes/, run.stdout)
  fs.rmSync(root, { recursive: true, force: true })
}

// An import in one file must not make a bare call in another file a write.
// The resolution is per file, and a set leaked across files would report the
// local helper above the moment any other file imported the name.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/importer.rs": `
use std::env::set_var;

#[test]
fn writes() {
    set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
    "crates/thing/src/tests/neighbour.rs": `
fn set_var(key: &str, value: &str) {
    println!("{key}={value}");
}

#[test]
fn a_neighbours_import_does_not_reach_here() {
    set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, "the importing file must still be refused")
  assert.match(run.stderr, /importer.rs:6: bare set_var\(/, run.stderr)
  assert.doesNotMatch(run.stderr, /neighbour.rs/, `the neighbour must stay unreported: ${run.stderr}`)
  fs.rmSync(root, { recursive: true, force: true })
}

// An import binds in the scope it is written in, not across the whole file.
// The gate kept one map per file, so a `use` inside a nested module made
// every bare call of that name a write, including one in the outer scope that
// resolves to the file's own helper. rustc refuses an import and a definition
// of one name in the SAME scope, but these are two scopes, so both spellings
// are legal and they mean different functions.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/scope.rs": `
fn set_var(key: &str, value: &str) {
    println!("{key}={value}");
}

mod inner {
    use std::env::set_var;

    #[test]
    fn nested_write() {
        set_var("HARN_LLM_PROVIDER", "NESTED");
    }
}

#[test]
fn outer_helper_is_not_a_write() {
    set_var("HARN_LLM_PROVIDER", "OUTER");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  // NON-VACUITY. The nested call must still be reported, or this case would
  // pass with the gate reporting nothing at all.
  assert.equal(run.status, 1, `the nested import must still be a write, got: ${run.stdout}`)
  assert.match(run.stderr, /scope.rs:11: bare set_var\("HARN_LLM_PROVIDER"\)/, run.stderr)
  assert.match(run.stdout, /1 bare writes? across 1 sites?/, run.stdout)
  assert.doesNotMatch(run.stderr, /scope.rs:17/, `the outer helper must not be reported: ${run.stderr}`)
  fs.rmSync(root, { recursive: true, force: true })
}

// A function body is a scope too. Resolving only to the nearest enclosing
// MODULE put an import written inside a test on the whole file, where it lost
// to any narrower binding, so the call it was written for did not resolve and
// the gate printed a clean census for a file that writes. A one-name import
// at the top of a test is the ordinary spelling, not an exotic one.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/block.rs": `
fn set_var(key: &str, value: &str) {
    println!("{key}={value}");
}

#[test]
fn function_local_import_is_a_write() {
    use std::env::set_var;

    set_var("HARN_LLM_PROVIDER", "INNER");
}

#[test]
fn outer_helper_is_not_a_write() {
    set_var("HARN_LLM_PROVIDER", "OUTER");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  // NON-VACUITY, and the half that was actually broken: the inner call has to
  // be REPORTED. A gate that resolves nothing passes the outer assertion
  // below on its own.
  assert.equal(run.status, 1, `the function-local import must be a write, got: ${run.stdout}`)
  assert.match(run.stderr, /block.rs:10: bare set_var\("HARN_LLM_PROVIDER"\)/, run.stderr)
  assert.match(run.stdout, /1 bare writes? across 1 sites?/, run.stdout)
  assert.doesNotMatch(run.stderr, /block.rs:15/, `the outer helper must not be reported: ${run.stderr}`)
  fs.rmSync(root, { recursive: true, force: true })
}

// `self` in a brace group names the module itself. The use-tree flattener read
// the leaf as `std::env::self`, which matches neither a function nor the
// module, so the rename bound to nothing and the call was missed. The gate
// printed a clean census for a file with a write in it, which is the silent
// zero this whole issue is about.
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/selfalias.rs": `
use std::env::{self as e};

#[test]
fn writes_through_a_self_alias() {
    e::set_var("HARN_LLM_PROVIDER", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `a self-aliased module write must be refused, got: ${run.stdout}`)
  assert.match(run.stderr, /selfalias.rs:6: bare set_var\("HARN_LLM_PROVIDER"\)/, run.stderr)
  assert.match(run.stdout, /1 bare writes? across 1 sites?/, run.stdout)
  fs.rmSync(root, { recursive: true, force: true })
}

// `self` without a rename is the plain module, and the call is spelled
// `env::set_var`, which the path pattern already reads. Here to keep the
// `self` handling from being written as "only when renamed".
{
  const { root, baseline } = fixture({
    "crates/thing/src/tests/selfplain.rs": `
use std::env::{self, set_var};

#[test]
fn writes_through_both_spellings() {
    env::set_var("HARN_LLM_PROVIDER", "fixture");
    set_var("HARN_LLM_MODEL", "fixture");
}
`,
  })
  const run = runCheck(root, emptyBaseline(baseline))
  assert.equal(run.status, 1, `both spellings must be refused, got: ${run.stdout}`)
  assert.match(run.stderr, /selfplain.rs:6: bare set_var\("HARN_LLM_PROVIDER"\)/, run.stderr)
  assert.match(run.stderr, /selfplain.rs:7: bare set_var\("HARN_LLM_MODEL"\)/, run.stderr)
  fs.rmSync(root, { recursive: true, force: true })
}

// THE RESOLVER, AS A TABLE.
//
// Three review rounds on this file were one defect wearing three hats: a name
// resolved without the rule that governs it, file-wide, then module-wide, then
// at equal scope. Each round added the one case that had just been found. This
// enumerates the shapes instead, so the next gap is a row somebody has to
// decide about rather than a silence nobody sees.
//
// `rustc` states what the Rust compiler binds. `expected` is what the checker
// must report, and for every row but one they are the same thing. A row where
// they differ carries `blindSpot`, which names a shape the checker cannot see;
// such a row asserts today's answer so that teaching the checker that shape
// FAILS here and forces the note to be removed.
//
// One shape is deliberately absent. An explicit `use std::env::set_var;` beside
// a local `fn set_var` in the same scope is not a case, because rustc refuses
// it outright (E0255). Only a glob can be shadowed that way, which is the
// glob_shadowed row.
type ResolverShape = {
  file: string
  rustc: string
  src: string
  expected: string[]
  blindSpot?: string
}

const RESOLVER_SHAPES: ResolverShape[] = [
  {
    file: "explicit.rs",
    rustc: "an explicit import binds the write",
    expected: ["explicit.rs:6 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "renamed_item.rs",
    rustc: "a renamed import binds the same function under the new name",
    expected: ["renamed_item.rs:6 set_var"],
    src: `
use std::env::set_var as sv;

#[test]
fn t() {
    sv("A", "1");
}
`,
  },
  {
    file: "renamed_module.rs",
    rustc: "a renamed module makes the qualified call the same call",
    expected: ["renamed_module.rs:6 set_var"],
    src: `
use std::env as e;

#[test]
fn t() {
    e::set_var("A", "1");
}
`,
  },
  {
    file: "self_group.rs",
    rustc: "`self` in a brace group names the module, not an item in it",
    expected: ["self_group.rs:6 set_var"],
    src: `
use std::env::{self as e};

#[test]
fn t() {
    e::set_var("A", "1");
}
`,
  },
  {
    file: "glob_only.rs",
    rustc: "a glob binds a name nothing else binds",
    expected: ["glob_only.rs:6 set_var"],
    src: `
use std::env::*;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "glob_shadowed.rs",
    rustc: "an item shadows a glob; a glob name nothing shadows still binds",
    expected: ["glob_shadowed.rs:9 remove_var"],
    src: `
use std::env::*;

fn set_var(_k: &str, _v: &str) {}

#[test]
fn t() {
    set_var("A", "1");
    remove_var("A");
}
`,
  },
  {
    file: "fn_body.rs",
    rustc: "a function body is a scope, so the import binds only inside it",
    expected: ["fn_body.rs:7 set_var"],
    src: `
fn set_var(_k: &str, _v: &str) {}

#[test]
fn t() {
    use std::env::set_var;
    set_var("A", "1");
}

#[test]
fn u() {
    set_var("A", "1");
}
`,
  },
  {
    file: "bare_block.rs",
    rustc: "a bare block is a scope as well as a function body",
    expected: ["bare_block.rs:6 set_var"],
    src: `
#[test]
fn t() {
    {
        use std::env::set_var;
        set_var("A", "1");
    }
}
`,
  },
  {
    file: "super_path.rs",
    rustc: "`super::` names the enclosing module, where the import lives",
    expected: ["super_path.rs:7 set_var"],
    src: `
use std::env::set_var;

mod inner {
    #[test]
    fn t() {
        super::set_var("A", "1");
    }
}
`,
  },
  {
    file: "self_path.rs",
    rustc: "`self::` names this module, where the import lives",
    expected: ["self_path.rs:6 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    self::set_var("A", "1");
}
`,
  },
  {
    file: "pub_use.rs",
    rustc: "a re-export binds in this module as well as exporting onward",
    expected: ["pub_use.rs:6 set_var"],
    src: `
pub use std::env::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "impl_method.rs",
    rustc: "an inherent method of that name is not the environment write",
    expected: [],
    src: `
struct Thing;

impl Thing {
    fn set_var(&self, _k: &str, _v: &str) {}
}

#[test]
fn t() {
    let thing = Thing;
    thing.set_var("A", "1");
    Thing::set_var(&thing, "A", "1");
}
`,
  },
  {
    file: "fully_qualified.rs",
    rustc: "a full path needs no import, in either spelling",
    expected: ["fully_qualified.rs:4 set_var", "fully_qualified.rs:5 set_var"],
    src: `
#[test]
fn t() {
    std::env::set_var("A", "1");
    ::std::env::set_var("B", "2");
}
`,
  },
  {
    file: "local_only.rs",
    rustc: "with no import at all the bare name is the local helper",
    expected: [],
    src: `
fn set_var(_k: &str, _v: &str) {}

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "closure.rs",
    rustc: "a `let` shadows the import from where it is written, not above it",
    expected: ["closure.rs:6 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    set_var("A", "1");
    let set_var = |_k: &str, _v: &str| {};
    set_var("B", "2");
}
`,
  },
  {
    file: "fn_param.rs",
    rustc: "a parameter shadows the import inside that function only",
    expected: ["fn_param.rs:11 set_var"],
    src: `
use std::env::set_var;

fn helper(set_var: fn(&str, &str)) {
    set_var("A", "1");
}

#[test]
fn t() {
    helper(|_k, _v| {});
    set_var("B", "2");
}
`,
  },
  {
    file: "closure_param.rs",
    rustc: "a closure's parameter does not reach the code around the closure",
    expected: ["closure_param.rs:10 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    let run = |set_var: fn(&str, &str)| {
        set_var("A", "1");
    };
    run(|_k, _v| {});
    set_var("B", "2");
}
`,
  },
  {
    file: "match_arm.rs",
    rustc: "a binding pattern shadows within its arm and nowhere else",
    expected: ["match_arm.rs:12 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    let value = 1;
    match value {
        set_var => {
            set_var;
        }
    }
    set_var("A", "1");
}
`,
  },
  {
    file: "rebind.rs",
    rustc: "rebinding the function to a name is still the function",
    expected: ["rebind.rs:7 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    let set_var = std::env::set_var;
    set_var("A", "1");
}
`,
  },
  {
    file: "pattern_bindings.rs",
    rustc: "if-let, for, while-let and a guarded arm each bind into their own construct",
    expected: ["pattern_bindings.rs:21 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    if let Some(set_var) = maybe() {
        set_var("A", "1");
    }
    for set_var in items() {
        set_var("B", "2");
    }
    while let Some(set_var) = next() {
        set_var("C", "3");
    }
    match thing() {
        Some(set_var) if set_var("D") => {
            set_var("E", "5");
        }
        _ => {}
    }
    set_var("F", "6");
}
`,
  },
  {
    file: "pattern_paths.rs",
    rustc: "a qualified path and a field name bind nothing; a shorthand field binds",
    expected: ["pattern_paths.rs:8 set_var", "pattern_paths.rs:11 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    match thing() {
        Enum::set_var => {
            set_var("A", "1");
        }
        Thing { set_var: renamed } => {
            set_var("B", "2");
            drop(renamed);
        }
        Thing { set_var } => {
            set_var("C", "3");
        }
        _ => {}
    }
}
`,
  },
  {
    file: "const_pattern.rs",
    rustc: "a name that resolves to a constant is matched against, not bound",
    expected: ["const_pattern.rs:10 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    let value = 7;
    const set_var: i32 = 7;
    match value {
        set_var => {
            set_var("A", "1");
        }
        _ => {}
    }
}
`,
  },
  {
    file: "const_subpattern.rs",
    rustc: "a constant nested in a constructor pattern is matched against, not bound",
    expected: ["const_subpattern.rs:10 set_var"],
    src: `
use std::env::set_var;

const set_var: i32 = 7;

#[test]
fn t() {
    match value() {
        Some(set_var) => {
            set_var("A", "1");
        }
        _ => {}
    }
}
`,
  },
  {
    file: "reexport_bridge.rs",
    rustc: "a re-export renames the environment function, it does not replace it",
    expected: ["reexport_bridge.rs:9 set_var"],
    src: `
mod bridge {
    pub use std::env::set_var;
}
use bridge::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "local_bridge.rs",
    rustc: "the module declares the function, so the import is a helper",
    expected: [],
    src: `
mod b {
    pub fn set_var(_key: &str, _value: &str) {}
}
use b::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "impl_shadow.rs",
    rustc: "an associated fn of that name does not bind the bare call inside the method",
    expected: ["impl_shadow.rs:8 set_var"],
    src: `
use std::env::set_var;

struct Thing;
impl Thing {
    fn set_var(&self, _key: &str, _value: &str) {}
    fn test(&self) {
        set_var("IMPL_SCOPE_KEY", "1");
    }
}

#[test]
fn run() {
    Thing.test();
}
`,
  },
  {
    file: "trait_shadow.rs",
    rustc: "a trait's own method of that name does not bind the bare call in a default body",
    expected: ["trait_shadow.rs:7 set_var"],
    src: `
use std::env::set_var;

trait Writes {
    fn set_var(&self, _key: &str, _value: &str) {}
    fn test(&self) {
        set_var("TRAIT_SCOPE_KEY", "1");
    }
}
`,
  },
  {
    file: "bare_unbound.rs",
    rustc: "a bare call this file never bound came in by a route the reader did not follow",
    expected: ["bare_unbound.rs:4 set_var"],
    src: `
#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "crate_unreadable.rs",
    rustc: "a `crate::` path whose target is in another file is reported, not trusted",
    expected: ["crate_unreadable.rs:4 set_var"],
    src: `
#[test]
fn t() {
    crate::set_var("A", "1");
}
`,
  },
  {
    file: "foreign_path.rs",
    rustc: "a path through a module this file does not declare is reported",
    expected: ["foreign_path.rs:4 set_var"],
    src: `
#[test]
fn t() {
    other_crate::helpers::set_var("A", "1");
}
`,
  },
  {
    file: "crate_root_reexport.rs",
    rustc: "`crate::` names the crate root, where this file re-exports the write",
    expected: ["crate_root_reexport.rs:6 set_var"],
    src: `
pub use std::env::set_var;

#[test]
fn t() {
    crate::set_var("A", "1");
}
`,
  },
  {
    file: "crate_local_fn.rs",
    rustc: "`crate::` reaching a function this file declares is that function",
    expected: [],
    src: `
fn set_var(_key: &str, _value: &str) {}

#[test]
fn t() {
    crate::set_var("A", "1");
}
`,
  },
  {
    file: "crate_helper.rs",
    rustc: "`crate::` reaching a helper of another name is not either write",
    expected: [],
    src: `
fn helper(_key: &str, _value: &str) {}

#[test]
fn t() {
    crate::helper("A", "1");
}
`,
  },
  {
    file: "duplicate_module.rs",
    rustc: "a nested module shadows an outer one of the same name on the path that names it",
    expected: ["duplicate_module.rs:14 set_var"],
    src: `
mod bridge {
    pub fn set_var(_key: &str, _value: &str) {}
}
mod outer {
    pub mod bridge {
        pub use std::env::set_var;
    }
}
use outer::bridge::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "duplicate_module_local.rs",
    rustc: "the same two module names the other way round reach the local function",
    expected: [],
    src: `
mod bridge {
    pub use std::env::set_var;
}
mod outer {
    pub mod bridge {
        pub fn set_var(_key: &str, _value: &str) {}
    }
}
use outer::bridge::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "chained_local.rs",
    rustc: "the re-export chain ends at a function this file declares",
    expected: [],
    src: `
mod inner {
    pub fn set_var(_key: &str, _value: &str) {}
}
mod outer {
    pub use super::inner::set_var;
}
use outer::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "import_outside.rs",
    rustc: "the target is outside this file, so what it names cannot be read here",
    expected: ["import_outside.rs:6 set_var"],
    src: `
use crate::helpers::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "cfg_not_test.rs",
    rustc: "the import is absent from the test build, so the call is the test helper",
    expected: [],
    src: `
#[cfg(not(test))]
use std::env::set_var;

#[cfg(test)]
fn set_var(_key: &str, _value: &str) {}

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "cfg_feature.rs",
    rustc: "a feature gate is undecidable here, so the import is read as present",
    expected: ["cfg_feature.rs:7 set_var"],
    src: `
#[cfg(feature = "x")]
use std::env::set_var;

#[test]
fn t() {
    set_var("A", "1");
}
`,
  },
  {
    file: "bare_if_let.rs",
    rustc: "an irrefutable pattern in an if-let is a warning, not an error, and it binds",
    expected: [],
    src: `
use std::env::set_var;

#[test]
fn t() {
    if let set_var = pick() {
        set_var("A", "1");
    }
}
`,
  },
  {
    file: "const_if_let.rs",
    rustc: "the name resolves to a constant, so the pattern matches against it and binds nothing",
    expected: ["const_if_let.rs:9 set_var"],
    src: `
use std::env::set_var;

const set_var: i32 = 7;

#[test]
fn t() {
    if let set_var = 7 {
        set_var("A", "1");
    }
}
`,
  },
  {
    file: "explicit_over_glob.rs",
    rustc: "an explicit import beats a glob, so the helper is called and only the glob's name writes",
    expected: ["explicit_over_glob.rs:11 remove_var"],
    src: `
mod other {
    pub fn set_var(_key: &str, _value: &str) {}
}
use other::set_var;
use std::env::*;

#[test]
fn t() {
    set_var("A", "1");
    remove_var("B");
}
`,
  },
  {
    file: "rebind_spacing.rs",
    rustc: "spacing around the path separators names the same function",
    expected: ["rebind_spacing.rs:5 set_var"],
    src: `
#[test]
fn t() {
    let set_var = std :: env :: set_var;
    set_var("A", "1");
}
`,
  },
  {
    file: "const_out_of_scope.rs",
    rustc: "the constant is not visible here, so the pattern binds and the call is the binding",
    expected: [],
    src: `
use std::env::set_var;

fn unrelated_scope() {
    const set_var: i32 = 7;
    let _ = set_var;
}

#[test]
fn t() {
    if let Some(set_var) = value() {
        set_var("A", "1");
    }
}
`,
  },
  {
    file: "const_in_scope.rs",
    rustc: "the constant IS visible here, so the pattern matches against it and the call is the import",
    expected: ["const_in_scope.rs:8 set_var"],
    src: `
use std::env::set_var;

#[test]
fn t() {
    const set_var: i32 = 7;
    if let Some(set_var) = value() {
        set_var("A", "1");
    }
}
`,
  },
  {
    file: "bare_arm.rs",
    rustc: "with no constant of that name the arm binds, so the call is the binding",
    expected: [],
    blindSpot:
      "a bare identifier in a refutable position is a binding or a constant" +
      " pattern depending on a name this reader cannot always resolve, since the" +
      " constant may be declared in another module. It is answered as a BINDING." +
      " That looks like it trades a spurious write for a missed one, and it does" +
      " not: for an imported constant of this name to hide a write, the file" +
      " would have to import the environment function under the SAME name, which" +
      " is E0252 and does not compile. The only route left is a constant that is" +
      " itself a pointer to the environment function, which `const_alias.rs`" +
      " holds and which this reader misses in every pattern position anyway." +
      " Resolving names across modules closes the ambiguity",
    src: `
use std::env::set_var;

#[test]
fn t() {
    match value() {
        set_var => {
            set_var("A", "1");
        }
    }
}
`,
  },
  {
    file: "const_alias.rs",
    rustc: "the constant IS a pointer to the environment write, so the call reaches it",
    expected: ["const_alias.rs:7 set_var"],
    src: `
const set_var: unsafe fn(&'static str, &'static str) = std::env::set_var;

#[test]
fn t() {
    if let set_var = set_var {
        unsafe { set_var("A", "1") };
    }
}
`,
  },
  {
    file: "rebind_indirect.rs",
    rustc: "the value is the function, arriving by a route this reader cannot follow",
    expected: [],
    blindSpot:
      "a value binding is followed only when its initialiser is the written path" +
      " itself; one that arrives from a call, a field or a parameter is a value" +
      " this reader cannot classify, so the call through it is not reported",
    src: `
#[test]
fn t() {
    let set_var = pick();
    set_var("A", "1");
}

fn pick() -> fn(&str, &str) {
    std::env::set_var
}
`,
  },
  {
    file: "macro_body.rs",
    rustc: "expansion puts the imported write at the call site",
    expected: [],
    blindSpot:
      "the checker reads the file as written and does not expand macros, so a write" +
      " reached only through an expansion is not seen; teaching it expansion must" +
      " flip this row to one site and delete this note",
    src: `
use std::env::set_var;

macro_rules! pin {
    () => {
        set_var("A", "1")
    };
}

#[test]
fn t() {
    pin!();
}
`,
  },
]

{
  // NON-VACUITY, three ways. An empty table, a table that only ever expects
  // nothing, or a site reader that matches nothing would each make every
  // assertion below pass while measuring no resolution at all.
  assert.ok(RESOLVER_SHAPES.length >= 48, `the resolver table shrank to ${RESOLVER_SHAPES.length} rows`)
  const writing = RESOLVER_SHAPES.filter(shape => shape.expected.length > 0)
  const quiet = RESOLVER_SHAPES.filter(shape => shape.expected.length === 0)
  assert.ok(writing.length >= 35, `only ${writing.length} rows expect a write`)
  assert.ok(quiet.length >= 12, `only ${quiet.length} rows expect silence`)

  for (const shape of RESOLVER_SHAPES) {
    const { root, baseline } = fixture({ [`crates/thing/src/tests/${shape.file}`]: shape.src })
    const run = runCheck(root, emptyBaseline(baseline))
    const actual = run.stderr
      .split("\n")
      .map(line => /([a-z_]+\.rs:\d+): bare (\w+)\(/.exec(line))
      .filter((match): match is RegExpExecArray => match !== null)
      .map(match => `${match[1]} ${match[2]}`)
    const why = shape.blindSpot
      ? `${shape.file}: rustc ${shape.rustc}, and this row records a blind spot: ${shape.blindSpot}`
      : `${shape.file}: rustc ${shape.rustc}`
    assert.deepEqual(actual, shape.expected, `${why}\ngot: ${run.stderr}`)
    assert.equal(
      run.status,
      shape.expected.length > 0 ? 1 : 0,
      `${why}\nexit status disagrees with the reported sites: ${run.stdout}`,
    )
    fs.rmSync(root, { recursive: true, force: true })
  }

  // The blind-spot list is a ratchet, not a drawer. A row that stops being one
  // must lose its note, and a new one must be added here deliberately.
  const blind = RESOLVER_SHAPES.filter(shape => shape.blindSpot).map(shape => shape.file)
  assert.deepEqual(
    blind,
    ["bare_arm.rs", "rebind_indirect.rs", "macro_body.rs"],
    `the resolver's blind spots changed: ${blind.join(", ")}`,
  )
}

console.log("test-check-test-env-writes: OK")
