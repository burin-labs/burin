// A warm reading lets a pull request skip `harn-prewarm`, so a false warm
// sends every consumer to rebuild what the primer would have published.
import assert from "node:assert/strict"
import { existsSync } from "node:fs"
import { join } from "node:path"
import { test } from "node:test"
import { consumerKeys, fill, measureWarmth } from "../ci/harn-cache-warmth.ts"

const root = new URL("../..", import.meta.url).pathname
const env = { GITHUB_REPOSITORY: "o/r", GH_TOKEN: "t", GITHUB_REF: "refs/pull/1/merge", BURIN_DEFAULT_BRANCH: "main", RUNNER_OS: "Linux", RUNNER_ARCH: "X64" }
const keys = consumerKeys(root, { os: "Linux", arch: "X64" })
const listing = (entries: string[], status = 200) => async () =>
  new Response(JSON.stringify({ actions_caches: entries.map(key => ({ key })) }), { status })
const quiet = () => {}

test("the probe fills the fetch-harn restore keys a default consumer reads", () => {
  if (existsSync(join(root, ".harn-revision"))) {
    assert.equal(keys.length, 1)
    assert.match(keys[0], /^harn-source-runtime-v1-Linux-X64-[0-9a-f]{64}$/)
  } else {
    assert.equal(keys.length, 2)
    assert.match(keys[0], /^harn-release-runtime-v1-Linux-X64-[0-9a-f]{64}$/)
    assert.match(keys[1], /^harn-bytecode-v2-Linux-X64-[0-9a-f]{64}-[0-9a-f]{64}-pipelines\+scripts-lib\+scripts-tests$/)
  }
  assert.throws(() => fill("${{ github.sha }}", { inputs: {}, runner: {}, steps: {} }), /cannot fill/)
})

test("only exact published entries read warm; prefixes, errors and absence read cold", async () => {
  assert.equal(await measureWarmth(root, env, listing(keys), quiet), true)
  assert.equal(await measureWarmth(root, env, listing(keys.slice(0, -1)), quiet), false)
  assert.equal(await measureWarmth(root, env, listing(keys.map(key => `${key}-other`)), quiet), false)
  assert.equal(await measureWarmth(root, env, listing(keys, 502), quiet), false)
  assert.equal(await measureWarmth(root, { ...env, GH_TOKEN: "" }, listing(keys), quiet), false)
  assert.equal(await measureWarmth(root, env, async () => new Response("{}"), quiet), false)
})
