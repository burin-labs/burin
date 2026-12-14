// A change that deletes a public Harn function must leave no caller of it.
//
// `harn check` already rejects a direct call to a missing function, but only
// in .harn sources. A name reached by string dispatch, a host builtin table,
// or a Swift/Rust/TypeScript caller passes it. This census checks tracked
// sources for callable references and exact string dispatch names. Harn's
// compiler owns static imports and bare function-value references.
//
// The census is only as fresh as the tree it reads: #13143 removed
// `rule_paths` with a green census while #12938 added a caller on main. So a
// change that removes public functions must contain the current base. Branch
// changes start at their common ancestor; incoming additions are not removals.
// A pull-request merge commit contains the base by construction; locally it means
// merging `origin/main` first, and the check refuses a stale branch instead of
// reading absence of callers as success.
//
// Usage: node scripts/check-removed-harn-callers.ts [--base <rev>]

import { spawnSync } from "node:child_process"
import process from "node:process"

function git(args: string[], allowFailure = false): string {
  const env = { ...process.env }
  let encodedToken = ""
  // A reusable CI checkout can retain a partial-clone object store from an
  // earlier job. Give only this Git process the checkout's read token for lazy
  // GitHub blob fetches, without persisting a credential in the repository.
  if (env.GITHUB_ACTIONS === "true" && env.GITHUB_TOKEN) {
    const count = Number(env.GIT_CONFIG_COUNT ?? "0")
    if (!Number.isSafeInteger(count) || count < 0 || count > 100) throw new Error("Invalid Git configuration count")
    env.GIT_CONFIG_COUNT = String(count + 1)
    env[`GIT_CONFIG_KEY_${count}`] = "http.https://github.com/.extraheader"
    encodedToken = Buffer.from(`x-access-token:${env.GITHUB_TOKEN}`).toString("base64")
    env[`GIT_CONFIG_VALUE_${count}`] = `AUTHORIZATION: basic ${encodedToken}`
    env.GIT_TERMINAL_PROMPT = "0"
    for (const name of ["GIT_TRACE", "GIT_TRACE_CURL", "GIT_CURL_VERBOSE", "GIT_TRACE_PACKET"]) delete env[name]
  }
  const result = spawnSync("git", args, { encoding: "utf8", maxBuffer: 256 * 1024 * 1024, env })
  // `git grep` returns 1 for no matches; any other status is an unmeasured
  // census, never evidence that no caller exists.
  if (result.status !== 0 && !(allowFailure && result.status === 1)) {
    let message = result.stderr?.trim() || result.error?.message || `exit ${result.status}`
    if (env.GITHUB_TOKEN) message = message.replaceAll(env.GITHUB_TOKEN, "[redacted]")
    if (encodedToken) message = message.replaceAll(encodedToken, "[redacted]")
    throw new Error(`git ${args.join(" ")} failed: ${message}`)
  }
  return result.status === 0 ? result.stdout : ""
}

function defaultBase(): string {
  // In CI the first parent is the base tip: of the pull-request merge commit,
  // or of the commit that just landed on main. A local merge's first parent is
  // the branch itself, so locally the base is main.
  return process.env.GITHUB_ACTIONS === "true" ? "HEAD^1" : "origin/main"
}

const PUB_FN = /^-\s*pub\s+fn\s+([A-Za-z_][A-Za-z0-9_]*)\b/
const ANY_FN = (name: string) => new RegExp(`^\\s*(pub\\s+)?fn\\s+${name}\\b`)

// These names are also established data values. Explicit dispatch still wins;
// unknown exact strings remain conservative findings, including custom hosts.
const DATA_NAMESAKES = new Set([
  "tier0_deterministic", // Evidence authority tier.
  "repo_root", // Checkout-location fields, CLI options and credential receipts.
])

function declaresFunction(name: string, text: string): boolean {
  return new RegExp(`^\\s*(?:(?:pub(?:\\([^)]*\\))?|public|private|internal|fileprivate|export|async|static|const|unsafe)\\s+)*(?:fn|func|def|function)\\s+${name}\\b`).test(text)
    || new RegExp(`^\\s*(?:function\\s+)?${name}\\s*\\(\\s*\\)\\s*\\{`).test(text)
}

function isStringDispatch(name: string, text: string): boolean {
  // Host calls use a dispatch operation or a named function/pipeline argument.
  // Keep dispatch visible even when a function name is also a known data field.
  const literal = `["']${name}["']`
  return new RegExp(`\\b(?:dispatch|invoke|call)(?:Harn)?(?:Function|Pipeline)?\\s*\\([^)]*${literal}`).test(text)
    || new RegExp(`\\b(?:function(?:Name|_name)?|entrypoint|pipeline(?:Name|_name)?)\\s*:\\s*${literal}`).test(text)
    || new RegExp(`--(?:function|entrypoint)["']?\\s*[, ]\\s*${literal}`).test(text)
}

function removedPublicFunctions(diff: string): string[] {
  const names = new Set<string>()
  for (const line of diff.split("\n")) {
    const match = PUB_FN.exec(line)
    if (match) names.add(match[1])
  }
  return [...names].sort()
}

function main(): void {
  const args = process.argv.slice(2)
  const baseIndex = args.indexOf("--base")
  const base = baseIndex >= 0 ? args[baseIndex + 1] : defaultBase()
  if (!base) throw new Error("--base requires a revision")

  const baseSha = git(["rev-parse", "--verify", `${base}^{commit}`]).trim()
  const headSha = git(["rev-parse", "--verify", "HEAD^{commit}"]).trim()
  const ancestors = git(["merge-base", "--all", baseSha, headSha]).trim().split("\n").filter(Boolean)
  if (ancestors.length !== 1) throw new Error(`removed-harn-callers: expected one common ancestor, observed ${ancestors.length}`)
  const diff = git(["diff", "--no-ext-diff", "-U0", ancestors[0], headSha, "--", "*.harn"])
  // A public definition still present was moved, not removed.
  const removed = removedPublicFunctions(diff).map(name => {
    const hits = git(["grep", "-nw", name, headSha, "--", ".", ":!*.md", ":!*.diff", ":!*.patch", ":!changelog.d", ":!scripts/check-removed-harn-callers.ts"], true)
      .split("\n")
      .filter(Boolean)
      .map(hit => {
        const [, file, line, ...rest] = hit.split(":")
        return { file, line, text: rest.join(":") }
      })
    return { name, hits }
  }).filter(({ name, hits }) => !hits.some(hit => hit.file.endsWith(".harn")
    && ANY_FN(name).test(hit.text) && /^\s*pub\s/.test(hit.text)))
  if (removed.length === 0) {
    console.log("removed-harn-callers: no public Harn function removed")
    return
  }

  if (ancestors[0] !== baseSha) {
    console.error(
      `removed-harn-callers: this change removes ${removed.length} public Harn function(s) but does not contain ${base}.\n` +
        `Merge ${base} into the branch and rerun, so callers added there are counted.`,
    )
    process.exit(1)
  }

  // A private namesake is file-local, so references in its own file are its own.
  const failures: string[] = []
  for (const { name, hits } of removed) {
    const defFiles = new Set(hits.filter(hit => declaresFunction(name, hit.text)).map(def => def.file))
    for (const hit of hits) {
      if (/^\s*(?:\/\/|#|\/\*|\*)/.test(hit.text)) continue
      const bareCall = new RegExp(`(?<![.\\w])${name}\\s*\\(`).test(hit.text)
      const exactString = new RegExp(`["']${name}["'](?!\\s*:)`).test(hit.text)
      if (isStringDispatch(name, hit.text) || (!defFiles.has(hit.file) && bareCall)
        || (exactString && !DATA_NAMESAKES.has(name))) {
        failures.push(`${name}: ${hit.file}:${hit.line}:${hit.text}`)
      }
    }
  }

  if (failures.length > 0) {
    console.error(`removed-harn-callers: ${failures.length} reference(s) to removed public Harn functions:`)
    for (const failure of failures) console.error(`  ${failure}`)
    process.exit(1)
  }
  console.log(`removed-harn-callers: ${removed.length} removed public Harn function(s), 0 callers against ${base}`)
}

if (import.meta.url === `file://${process.argv[1]}`) main()
