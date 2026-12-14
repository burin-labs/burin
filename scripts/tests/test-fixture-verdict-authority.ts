import { execFileSync, spawnSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { resolve } from "node:path"

const repoRoot = resolve(import.meta.dirname, "../..")
const checker = resolve(repoRoot, "scripts/check-fixture-verdict-authority.ts")
const nodeArgs = ["--experimental-strip-types", "--no-warnings", checker]
const root = mkdtempSync(resolve(tmpdir(), "fixture-verdict-authority-"))
// The fixture holds a Git repository; a failed assertion must not strand it.
process.on("exit", () => rmSync(root, { recursive: true, force: true }))

function write(name: string, contents: string): string {
  const path = resolve(root, name)
  writeFileSync(path, contents)
  return path
}

const validHarn = write(
  "valid.harn",
  `const fixtures = [
  {outer: {verification: "PASS", verificationPassed: true}},
  {verification: "FAIL", verification_passed: false},
  {verification: "PASS", verificationPassed: false},
  {verification: "PASS", expectMissingVerificationAuthority: true},
]
fn fixture(verification: string, verification_passed: bool) -> dict {
  return {verification: verification, verificationPassed: verification_passed}
}
`,
)
const omittedHarn = write("omitted.harn", `const fixture = {nested: {verification: "FAIL"}}\n`)
const nonBoolHarn = write(
  "non-bool.harn",
  `const fixtures = [
  {verification: "PASS", verificationPassed: "true"},
  {verification: "FAIL", verificationPassed: {}},
]
`,
)
const derivedHarn = write(
  "derived.harn",
  `fn fixture(verification: string) -> dict {
  return {verification: verification, verificationPassed: verification == "PASS"}
}
`,
)
const validJsonl = write(
  "valid.jsonl",
  `{"nested":{"verification":"PASS","verificationPassed":true}}\n{"items":[{"verification":"skip","verification_passed":false}]}\n{"verification":"PASS","expectMissingVerificationAuthority":true}\n`,
)
const omittedJsonl = write("omitted.jsonl", `{"nested":[{"verification":"FAIL"}]}\n`)

const repositoryRoot = resolve(root, "repository")
const repositoryTests = resolve(repositoryRoot, "scripts/tests")
const ignoredRuntime = resolve(repositoryTests, ".harn-tmp/race")
mkdirSync(ignoredRuntime, { recursive: true })
writeFileSync(resolve(repositoryRoot, ".gitignore"), ".harn*/\n")
writeFileSync(
  resolve(repositoryTests, "new-fixture.jsonl"),
  `{"verification":"PASS","verificationPassed":true}\n`,
)
writeFileSync(resolve(ignoredRuntime, "trials-corpus.json"), `{"verification":"FAIL"}\n`)
execFileSync("git", ["init", "--quiet"], { cwd: repositoryRoot })

execFileSync(process.execPath, [...nodeArgs, validHarn, validJsonl], { cwd: repoRoot, stdio: "pipe" })
execFileSync(process.execPath, [...nodeArgs, "--repo-root", repositoryRoot], {
  cwd: repoRoot,
  stdio: "pipe",
})

writeFileSync(resolve(repositoryTests, "new-fixture.jsonl"), `{"verification":"FAIL"}\n`)
const visibleNewFixture = spawnSync(
  process.execPath,
  [...nodeArgs, "--repo-root", repositoryRoot],
  { cwd: repoRoot, encoding: "utf8" },
)
if (visibleNewFixture.status === 0 || !visibleNewFixture.stderr.includes("new-fixture.jsonl")) {
  throw new Error(`expected the non-ignored new fixture to remain visible: ${visibleNewFixture.stderr}`)
}

for (const invalid of [omittedHarn, nonBoolHarn, derivedHarn, omittedJsonl]) {
  const result = spawnSync(process.execPath, [...nodeArgs, invalid], { cwd: repoRoot, encoding: "utf8" })
  if (result.status === 0 || result.stderr.trim() === "") {
    throw new Error(`expected structural omission failure for ${invalid}: ${result.stderr}`)
  }
}

console.log("fixture-verdict-authority self-test: passed")
