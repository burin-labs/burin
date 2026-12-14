import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { chmodSync, mkdirSync, mkdtempSync, renameSync, rmSync, unlinkSync, writeFileSync } from "node:fs"
import { devNull, tmpdir } from "node:os"
import { delimiter, join } from "node:path"
import { test } from "node:test"
import { fileURLToPath } from "node:url"

const checker = fileURLToPath(new URL("../check-removed-harn-callers.ts", import.meta.url))

for (const { name, dataStatus } of [
  { name: "removed_helper", dataStatus: 1 },
  { name: "repo_root", dataStatus: 0 },
]) test(`removed ${name}: branch lineage and host namesakes keep callers visible`, () => {
  const root = mkdtempSync(join(tmpdir(), "removed-harn-callers-"))
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    GIT_CONFIG_GLOBAL: devNull, GIT_CONFIG_NOSYSTEM: "1",
    GIT_AUTHOR_NAME: "Fixture", GIT_AUTHOR_EMAIL: "fixture@example.invalid",
    GIT_COMMITTER_NAME: "Fixture", GIT_COMMITTER_EMAIL: "fixture@example.invalid",
  }
  const git = (...args: string[]) => {
    const result = spawnSync("git", ["-c", `core.hooksPath=${devNull}`, ...args], {
      cwd: root, env, encoding: "utf8",
    })
    assert.equal(result.status, 0, result.stderr)
    return result.stdout.trim()
  }
  const commit = () => {
    git("add", "--all")
    git("-c", "commit.gpgsign=false", "commit", "-m", "fixture")
  }
  const check = (base: string) => spawnSync(process.execPath, [
    "--experimental-strip-types", "--no-warnings", checker, "--base", base,
  ], { cwd: root, env, encoding: "utf8" })
  const write = (file: string, text: string) => writeFileSync(join(root, file), text.replaceAll("removed_helper", name))
  try {
    git("init", "--initial-branch=main")
    write("owner.harn", "pub fn removed_helper() { return 1 }\n")
    write("host.rs", "let removed_helper = 7;\nconsume(&removed_helper);\n")
    commit()
    const base = git("rev-parse", "HEAD")
    git("branch", "feature")
    write("incoming.harn", "pub fn incoming_helper() { return 2 }\n")
    write("incoming.ts", 'dispatch("removed_helper");\n')
    commit()
    const main = git("rev-parse", "HEAD")
    git("switch", "feature")
    write("feature.harn", "pub fn feature_helper() { return 3 }\n")
    commit()
    const incoming = check(main)
    assert.equal(incoming.status, 0, incoming.stderr)
    assert.match(incoming.stdout, /no public Harn function removed/)

    renameSync(join(root, "owner.harn"), join(root, "moved.harn"))
    commit()
    const moved = check(main)
    assert.equal(moved.status, 0, moved.stderr)
    assert.match(moved.stdout, /no public Harn function removed/)

    unlinkSync(join(root, "moved.harn"))
    commit()
    const stale = check(main)
    assert.equal(stale.status, 1, stale.stdout)
    assert.match(stale.stderr, /does not contain/)
    git("-c", "commit.gpgsign=false", "merge", "--no-edit", main)
    const newCaller = check(main)
    assert.equal(newCaller.status, 1, newCaller.stdout)
    assert.match(newCaller.stderr, /1 reference\(s\)/)
    assert.match(newCaller.stderr, /incoming\.ts:1:/)
    unlinkSync(join(root, "incoming.ts"))
    commit()
    const variable = check(base)
    assert.equal(variable.status, 0, variable.stderr)
    assert.match(variable.stdout, /1 removed public Harn function\(s\), 0 callers/)

    write("host.rs", 'fn removed_helper() -> i32 { 7 }\nlet value = removed_helper();\n')
    write("host.sh", 'removed_helper() { pwd; }\nremoved_helper\n')
    commit()
    const namesakes = check(base)
    assert.equal(namesakes.status, 0, namesakes.stderr)
    assert.match(namesakes.stdout, /1 removed public Harn function\(s\), 0 callers/)

    write("fields.harn", 'fn options(input: dict) { return {removed_helper: input_string(input, "removed_helper", "."), name: "removed_helper"} }\n')
    write("host.sh", 'removed_helper() { pwd; }\nremoved_helper\nadd("removed_helper", "data")\n')
    write("data.py", 'assert values["removed_helper"]["exists"] is True\n')
    commit()
    const data = check(base)
    assert.equal(data.status, dataStatus, data.stderr)
    for (const file of ["fields.harn", "host.sh", "data.py"]) unlinkSync(join(root, file))

    write("host.rs", 'fn removed_helper() -> i32 { 7 }\ndispatch("removed_helper");\n')
    commit()
    const shadowedDispatch = check(base)
    assert.equal(shadowedDispatch.status, 1, shadowedDispatch.stdout)
    assert.match(shadowedDispatch.stderr, /1 reference\(s\)/, "a host namesake cannot hide Harn dispatch")

    write("host.rs", 'removed_helper();\ndispatch("removed_helper");\n')
    write("binding.swift", 'runtime.call(functionName: "removed_helper")\n')
    write("binding.ts", 'runtime.call("removed_helper")\nconst args = ["--function", "removed_helper"]\n')
    commit()
    const callable = check(base)
    assert.equal(callable.status, 1, callable.stdout)
    assert.match(callable.stderr, /5 reference\(s\)/)
    assert(callable.stderr.includes(`host.rs:1:${name}()`))
    assert(callable.stderr.includes(`host.rs:2:dispatch("${name}")`))
    assert.match(callable.stderr, /binding\.swift:1:/)
    assert.match(callable.stderr, /binding\.ts:1:/)
    assert.match(callable.stderr, /binding\.ts:2:/)

    const bin = join(root, "bin")
    mkdirSync(bin)
    const realGit = spawnSync("which", ["git"], { encoding: "utf8" }).stdout.trim()
    const wrapper = join(bin, "git")
    writeFileSync(wrapper, '#!/bin/sh\nif [ "$1" = grep ]; then echo "fixture search failed" >&2; exit 2; fi\nexec "$REAL_GIT" "$@"\n')
    chmodSync(wrapper, 0o755)
    const failedSearch = spawnSync(process.execPath, [
      "--experimental-strip-types", "--no-warnings", checker, "--base", base,
    ], { cwd: root, env: { ...env, PATH: `${bin}${delimiter}${env.PATH}`, REAL_GIT: realGit }, encoding: "utf8" })
    assert.notEqual(failedSearch.status, 0, "an unreadable caller census cannot pass")
    assert.match(failedSearch.stderr, /fixture search failed/)
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})

test("a CI partial checkout hydrates the parent diff without persisting its read token", () => {
  const root = mkdtempSync(join(tmpdir(), "removed-harn-partial-"))
  const source = join(root, "source")
  const checkout = join(root, "checkout")
  const bin = join(root, "bin")
  mkdirSync(source)
  mkdirSync(bin)
  const env: NodeJS.ProcessEnv = {
    ...process.env, GIT_CONFIG_GLOBAL: devNull, GIT_CONFIG_NOSYSTEM: "1",
    GIT_AUTHOR_NAME: "Fixture", GIT_AUTHOR_EMAIL: "fixture@example.invalid",
    GIT_COMMITTER_NAME: "Fixture", GIT_COMMITTER_EMAIL: "fixture@example.invalid",
  }
  const git = (cwd: string, ...args: string[]) => {
    const result = spawnSync("git", ["-c", `core.hooksPath=${devNull}`, ...args], { cwd, env, encoding: "utf8" })
    assert.equal(result.status, 0, result.stderr)
    return result.stdout.trim()
  }
  try {
    git(source, "init", "--initial-branch=main")
    git(source, "config", "uploadpack.allowFilter", "true")
    writeFileSync(join(source, "owner.harn"), "pub fn removed_helper() { return 1 }\n")
    git(source, "add", ".")
    git(source, "-c", "commit.gpgsign=false", "commit", "-m", "base")
    const base = git(source, "rev-parse", "HEAD")
    writeFileSync(join(source, "owner.harn"), "fn replacement() { return 2 }\n")
    git(source, "add", ".")
    git(source, "-c", "commit.gpgsign=false", "commit", "-m", "head")
    git(root, "clone", "--filter=blob:none", "--no-checkout", `file://${source}`, checkout)
    git(checkout, "checkout", "main")
    const missing = spawnSync("git", ["cat-file", "-e", `${base}:owner.harn`], {
      cwd: checkout, env: { ...env, GIT_NO_LAZY_FETCH: "1" }, encoding: "utf8",
    })
    assert.notEqual(missing.status, 0, "the parent blob must actually be absent before the check")
    renameSync(source, `${source}-offline`)
    const offline = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", checker, "--base", base], {
      cwd: checkout, env: { ...env, GIT_TERMINAL_PROMPT: "0" }, encoding: "utf8",
    })
    assert.notEqual(offline.status, 0, "an unavailable parent blob must fail the census")
    renameSync(`${source}-offline`, source)
    const realGit = spawnSync("which", ["git"], { encoding: "utf8" }).stdout.trim()
    const wrapper = join(bin, "git")
    writeFileSync(wrapper, '#!/bin/sh\ncase "$1" in diff|grep)\n[ "$GIT_CONFIG_COUNT" = 2 ] || exit 81\n[ "$GIT_CONFIG_KEY_1" = "http.https://github.com/.extraheader" ] || exit 82\n[ "$GIT_CONFIG_VALUE_1" = "$EXPECTED_HEADER" ] || exit 83\nesac\nexec "$REAL_GIT" "$@"\n')
    chmodSync(wrapper, 0o755)
    const token = "fixture-read-token"
    const check = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", checker, "--base", base], {
      cwd: checkout,
      env: { ...env, PATH: `${bin}${delimiter}${env.PATH}`, REAL_GIT: realGit, GITHUB_ACTIONS: "true", GITHUB_TOKEN: token,
        GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: "core.quotepath", GIT_CONFIG_VALUE_0: "false",
        EXPECTED_HEADER: `AUTHORIZATION: basic ${Buffer.from(`x-access-token:${token}`).toString("base64")}` },
      encoding: "utf8",
    })
    assert.equal(check.status, 0, check.stderr)
    assert.match(check.stdout, /1 removed public Harn function\(s\), 0 callers/)
    assert(!check.stdout.includes(token) && !check.stderr.includes(token))
    assert.equal(spawnSync("git", ["cat-file", "-e", `${base}:owner.harn`], {
      cwd: checkout, env: { ...env, GIT_NO_LAZY_FETCH: "1" }, encoding: "utf8",
    }).status, 0, "the missing parent blob was hydrated")
    assert.equal(spawnSync("git", ["config", "--local", "--get-regexp", "extraheader"], {
      cwd: checkout, env, encoding: "utf8",
    }).status, 1, "the checkout must not retain a credential")
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})
