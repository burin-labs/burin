import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"
import { createServer } from "node:http"
import { fetchWithTransientRetry } from "../lib/transient-read-retry.ts"
import { mappedOwner, verifyWebProvenance } from "../release/web-bundle-provenance.mjs"

const resources = "Sources/BurinApp/Resources"
const manifest = JSON.parse(readFileSync("scripts/release/third-party-notices/web-provenance.json"))
const notices = readFileSync("scripts/release/third-party-notices/web-bundles.txt")
verifyWebProvenance(manifest, resources, notices)
const expected = { manifest, notices }
verifyWebProvenance(manifest, resources, notices, expected)
const forgedNotices = notices.toString().replace("Permission is hereby granted", "A fabricated license permission")
assert.notEqual(forgedNotices, notices.toString(), "the control changes an actual license body")
const forgedManifest = { ...manifest, noticesSha256: createHash("sha256").update(forgedNotices).digest("hex") }
assert.throws(() => verifyWebProvenance(forgedManifest, resources, forgedNotices, expected), /canonical/)
const changed = (edit) => { const copy = structuredClone(manifest); edit(copy); return copy }
assert.throws(() => verifyWebProvenance({ ...manifest, components: [] }, resources, notices), /census/)
assert.throws(() => verifyWebProvenance(changed((m) => m.bundles.pop()), resources, notices), /census/)
assert.throws(() => verifyWebProvenance(changed((m) => m.bundles[1] = m.bundles[0]), resources, notices), /duplicate/)
assert.throws(() => verifyWebProvenance(changed((m) => m.bundles[0].sha256 = "0".repeat(64)), resources, notices), /stale bundled/)
assert.throws(() => verifyWebProvenance(changed((m) => m.components[0].files = []), resources, notices), /uncovered/)
assert.throws(() => verifyWebProvenance(manifest, resources, Buffer.from("altered notices")), /stale/)
// Peer suffixes must never become the package version. This real Mermaid
// source path previously misidentified debug 4.3.7 as supports-color 8.1.1.
assert.deepEqual(await mappedOwner("../../../node_modules/.pnpm/debug@4.3.7_supports-color@8.1.1/node_modules/debug/src/browser.js", {}),
  { name: "debug", version: "4.3.7", file: "src/browser.js" })
await assert.rejects(mappedOwner("../../unowned-library/source.js", {}), /unowned bundled source/)

// An upstream read that hangs past its timeout or answers 5xx is asked again;
// a 404 is an answer and is read once.
process.env.BURIN_TRANSIENT_FIRST_BACKOFF_MS = "5"
let answers = ["hang", 503, 200]
let asked = 0
const server = createServer((_, response) => {
  const answer = answers[Math.min(asked++, answers.length - 1)]
  if (answer === "hang") return
  response.writeHead(answer)
  response.end(answer === 200 ? "ok" : "no")
})
await new Promise((ready) => server.listen(0, "127.0.0.1", ready))
const upstream = `http://127.0.0.1:${server.address().port}/`
assert.equal(await fetchWithTransientRetry(upstream, (response) => response.text(), 300), "ok")
assert.equal(asked, 3, "the hung and the 503 attempts were each asked again")
answers = [404]
asked = 0
assert.equal(await fetchWithTransientRetry(upstream, async (response) => response.status, 300), 404)
assert.equal(asked, 1)
server.closeAllConnections()
server.close()
console.log(`web provenance:${manifest.bundles.length} actual bundles, ${manifest.components.length} covered components; altered and empty evidence refused`)
