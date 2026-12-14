#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Negative control for the `no_system_bordered_button_style` SwiftLint rule:
// the system bordered styles must be flagged in view code and allowed inside
// the design system, so the rule cannot pass vacuously.

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const config = path.join(repoRoot, ".swiftlint.yml")
const RULE = "no_system_bordered_button_style"

const source = (style: string) =>
  `import SwiftUI\nstruct V: View {\n  var body: some View {\n    Button("Go") {}.buttonStyle(${style})\n  }\n}\n`

// Binary-independent control: the configured pattern itself must match the
// system styles and spare the Burin ones, so a runner without SwiftLint still
// exercises the rule.
const yml = fs.readFileSync(config, "utf8")
const block = yml.slice(yml.indexOf(`  ${RULE}:`))
const pattern = /^\s+regex: '(.*)'$/m.exec(block)?.[1]
assert.ok(pattern, `${RULE} must declare a regex`)
const re = new RegExp(pattern)
for (const style of [".bordered", ".borderedProminent"]) {
  assert.ok(re.test(source(style)), `${style} must match the rule pattern`)
}
for (const style of [".burinStandard", ".burinPrimary", ".borderless", ".plain"]) {
  assert.ok(!re.test(source(style)), `${style} must not match the rule pattern`)
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "swiftlint-button-style-"))
try {
  const write = (rel: string, body: string) => {
    const file = path.join(tmp, rel)
    fs.mkdirSync(path.dirname(file), { recursive: true })
    fs.writeFileSync(file, body)
    return file
  }
  const lint = (file: string) =>
    spawnSync("swiftlint", ["lint", "--strict", "--no-cache", "--config", config, "--reporter", "json", file], {
      cwd: tmp,
      encoding: "utf8",
    })
  const flagged = (file: string) =>
    (JSON.parse(lint(file).stdout || "[]") as { rule_id: string }[]).some((v) => v.rule_id === RULE)

  if (spawnSync("swiftlint", ["version"]).error) {
    console.log("ok: rule pattern checked; SwiftLint binary absent, integration cases skipped")
    process.exit(0)
  }

  for (const style of [".bordered", ".borderedProminent"]) {
    assert.ok(flagged(write("Sources/BurinApp/Views/Bad.swift", source(style))), `${style} must be flagged in view code`)
  }
  assert.ok(
    !flagged(write("Sources/BurinApp/Views/Good.swift", source(".burinStandard"))),
    "Burin styles must not be flagged",
  )
  assert.ok(
    !flagged(write("Sources/BurinApp/Config/DesignSystem/Owner.swift", source(".bordered"))),
    "the design system may use the system styles",
  )
  console.log("ok: swiftlint button-style rule flags system styles outside the design system")
} finally {
  fs.rmSync(tmp, { recursive: true, force: true })
}
