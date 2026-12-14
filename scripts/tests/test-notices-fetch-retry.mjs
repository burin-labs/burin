import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { fetchPinnedRevision } from "../release/third-party-notices.mjs"

function gitError(stderr) {
  return Object.assign(new Error("git exited 128"), { stderr })
}

function harness({ fetchResults, presentAfter = Infinity }) {
  const calls = { fetch: 0, sleeps: [] }
  return {
    calls,
    options: {
      label: "pkg@abc",
      deadline: Infinity,
      present: async () => calls.fetch >= presentAfter,
      fetch: async () => {
        const result = fetchResults[calls.fetch++]
        if (result instanceof Error) throw result
      },
      sleep: async (ms) => calls.sleeps.push(ms),
    },
  }
}

const reset = gitError("fatal: unable to access 'https://github.com/o/r/': Connection reset by peer")

test("a transient fault retries and then succeeds", async () => {
  const { calls, options } = harness({ fetchResults: [reset, reset, undefined], presentAfter: 3 })
  await fetchPinnedRevision(options)
  assert.equal(calls.fetch, 3)
  assert.deepEqual(calls.sleeps, [5000, 10000])
})

test("a permanent fault fails on the first attempt with git's text", async () => {
  const missing = gitError("fatal: remote error: upload-pack: not our ref abc")
  const { calls, options } = harness({ fetchResults: [missing] })
  await assert.rejects(fetchPinnedRevision(options), /pkg@abc fetch failed: git exited 128: fatal: remote error: upload-pack: not our ref abc/)
  assert.equal(calls.fetch, 1)
  assert.deepEqual(calls.sleeps, [])
})

for (const code of [401, 403, 404]) {
  test(`an HTTP ${code} refusal fails on the first attempt despite git's "unable to access" prefix`, async () => {
    const refused = gitError(`fatal: unable to access 'https://github.com/o/r/': The requested URL returned error: ${code}`)
    const { calls, options } = harness({ fetchResults: [refused, refused, refused] })
    await assert.rejects(fetchPinnedRevision(options), new RegExp(`fetch failed: .*returned error: ${code}`))
    assert.equal(calls.fetch, 1)
    assert.deepEqual(calls.sleeps, [])
  })
}

test("a refused connection to GitHub retries", async () => {
  const refused = gitError("fatal: unable to access 'https://github.com/o/r/': Failed to connect to github.com port 443 after 3 ms: Couldn't connect to server")
  const { calls, options } = harness({ fetchResults: [refused, undefined], presentAfter: 2 })
  await fetchPinnedRevision(options)
  assert.equal(calls.fetch, 2)
  assert.deepEqual(calls.sleeps, [5000])
})

test("an HTTP 503 retries", async () => {
  const unavailable = gitError("fatal: unable to access 'https://github.com/o/r/': The requested URL returned error: 503")
  const { calls, options } = harness({ fetchResults: [unavailable, undefined], presentAfter: 2 })
  await fetchPinnedRevision(options)
  assert.equal(calls.fetch, 2)
})

test("a fetch killed at its timeout retries and counts toward the bound", async () => {
  const killed = new Error("git exceeded its 90000ms deadline")
  const { calls, options } = harness({ fetchResults: [killed, killed, killed, killed] })
  await assert.rejects(fetchPinnedRevision(options), /after 3 attempts: git exceeded its 90000ms deadline/)
  assert.equal(calls.fetch, 3)
})

test("query-string and header-style tokens are redacted", async () => {
  const leaked = gitError("fatal: unable to access 'https://h/r?access_token=sekrit&x=1 x-access-token:sekrit2': RPC failed")
  const { options } = harness({ fetchResults: [leaked, leaked, leaked] })
  await assert.rejects(fetchPinnedRevision(options), (error) => !/sekrit/.test(error.message) && error.message.includes("access_token=***"))
})

test("a persistent transient fault stops at the bound", async () => {
  const { calls, options } = harness({ fetchResults: [reset, reset, reset, reset] })
  await assert.rejects(fetchPinnedRevision(options), /after 3 attempts: .*Connection reset by peer/)
  assert.equal(calls.fetch, 3)
})

test("a zero-exit fetch that never delivers the commit stops at the bound", async () => {
  const { calls, options } = harness({ fetchResults: [undefined, undefined, undefined, undefined] })
  await assert.rejects(fetchPinnedRevision(options), /after 3 attempts: fetch exited 0 without the commit/)
  assert.equal(calls.fetch, 3)
})

test("no attempt starts past the shared deadline", async () => {
  const { calls, options } = harness({ fetchResults: [reset, reset, reset] })
  let clock = 0
  await assert.rejects(
    fetchPinnedRevision({ ...options, deadline: 10, now: () => (clock += 8) }),
    /exceeded the Swift fetch budget/,
  )
  assert.equal(calls.fetch, 1)
})

test("credentials in a URL are redacted from the error", async () => {
  const leaked = gitError("fatal: unable to access 'https://user:tok@github.com/o/r/': Could not resolve host")
  const { options } = harness({ fetchResults: [leaked, leaked, leaked] })
  await assert.rejects(fetchPinnedRevision(options), (error) => !error.message.includes("tok") && error.message.includes("https://***@"))
})

test("real git: an unknown revision is permanent and fails after one fetch", async () => {
  const root = mkdtempSync(join(tmpdir(), "notices-fetch-"))
  try {
    const origin = join(root, "origin")
    execFileSync("git", ["init", "--quiet", origin])
    execFileSync("git", ["-C", origin, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "--quiet", "--allow-empty", "-m", "x"])
    const bare = join(root, "cache.git")
    execFileSync("git", ["init", "--quiet", "--bare", bare])
    const missing = "0123456789abcdef0123456789abcdef01234567"
    let fetches = 0
    const run = (args) => {
      try {
        execFileSync("git", ["-C", bare, ...args], { stdio: ["ignore", "ignore", "pipe"] })
        return true
      } catch (error) {
        throw Object.assign(new Error(`git exited ${error.status}`), { stderr: String(error.stderr) })
      }
    }
    await assert.rejects(
      fetchPinnedRevision({
        label: "pkg@missing",
        deadline: Infinity,
        present: async () => { try { return run(["cat-file", "-e", `${missing}^{commit}`]) } catch { return false } },
        fetch: async () => { fetches++; run(["fetch", "--quiet", "--depth=1", `file://${origin}`, missing]) },
        sleep: async () => assert.fail("a permanent fault must not back off"),
      }),
      /pkg@missing fetch failed: git exited \d+: /,
    )
    assert.equal(fetches, 1)
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})
