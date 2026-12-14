import assert from "node:assert/strict"
import { appendFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { test } from "node:test"

import { checkSessionUpdateConsumers } from "../check-session-update-consumers.ts"
import { gateReadFile, gateReadScope } from "../lib/gate-evidence.ts"

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..")
const GATE = "check-session-update-consumers"

test("the actual gate refuses raw lookups in new Swift projections and existing Rust consumers", (context) => {
  const root = mkdtempSync(path.join(tmpdir(), "burin-session-update-gate-"))
  context.after(() => rmSync(root, { recursive: true, force: true }))
  const scope = gateReadScope(GATE)
  for (const relative of [...scope.reads.map((entry) => entry.root), ...Object.values(scope.files)]) {
    const destination = path.join(root, relative)
    mkdirSync(path.dirname(destination), { recursive: true })
    cpSync(path.join(ROOT, relative), destination, { recursive: true })
  }

  const baseline = checkSessionUpdateConsumers(root)
  assert.deepEqual(baseline.failures, [])
  assert.ok(baseline.kinds.includes("worker_update"))
  assert.ok(baseline.kinds.includes("reminder_emitted"))
  assert.ok(baseline.projectionCount > 2)

  const swift = path.join(scope.reads[1].root, "NewProjection.swift")
  writeFileSync(path.join(root, swift), 'let payload = envelope["_meta"]?["harn"]\n')
  assert.match(checkSessionUpdateConsumers(root).failures.join("\n"), /NewProjection.swift:1 reads raw/)

  // Documentation can explain the namespace without counting as a decoder.
  writeFileSync(path.join(root, swift), '// envelope["_meta"]?["harn"] is decoded at the seam.\n')
  assert.deepEqual(checkSessionUpdateConsumers(root).failures, [])

  const rust = path.join(root, gateReadFile(GATE, "rustProjection"))
  const source = readFileSync(rust, "utf8")
  for (const lookup of ['payload.get("_meta")', 'payload["_meta"]', 'payload.pointer("/_meta/harn")']) {
    writeFileSync(rust, source)
    appendFileSync(rust, `\nlet metadata = ${lookup};\n`)
    assert.match(checkSessionUpdateConsumers(root).failures.join("\n"), /events.rs:\d+ reads raw/)
  }
  writeFileSync(rust, source)
  assert.deepEqual(checkSessionUpdateConsumers(root).failures, [])

  // A union that gains a kind is red until both consumer tables name it.
  const generatedSwift = path.join(root, gateReadFile(GATE, "generatedSwift"))
  const swiftUnion = readFileSync(generatedSwift, "utf8")
  writeFileSync(
    generatedSwift,
    swiftUnion.replace(
      "    case worker_update(HarnACPWorkerUpdate)\n",
      "    case worker_update(HarnACPWorkerUpdate)\n    case candidate_v2(HarnACPWorkerUpdate)\n",
    ),
  )
  const rustUnionDir = path.join(root, scope.reads[0].root)
  const rustUnionFile = path.join(rustUnionDir, "methods-002.generated.rs")
  const rustUnion = readFileSync(rustUnionFile, "utf8")
  writeFileSync(
    rustUnionFile,
    rustUnion.replace('Some("worker_update") =>', 'Some("candidate_v2") => (),\n                Some("worker_update") =>'),
  )
  assert.match(checkSessionUpdateConsumers(root).failures.join("\n"), /does not consume: candidate_v2/)
  writeFileSync(generatedSwift, swiftUnion)
  writeFileSync(rustUnionFile, rustUnion)

  const transcript = path.join(root, scope.reads[1].root)
  rmSync(transcript, { recursive: true })
  mkdirSync(transcript)
  assert.throws(() => checkSessionUpdateConsumers(root), /discovered no Swift transcript projection files/)
})
