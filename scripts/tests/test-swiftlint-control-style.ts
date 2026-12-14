#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Negative control for the `no_system_rounded_text_field_style` and
// `no_system_toggle_style` SwiftLint rules: the system styles must be flagged in
// view code and allowed inside the design system, so neither rule can pass vacuously.

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const config = path.join(repoRoot, ".swiftlint.yml")
const yml = fs.readFileSync(config, "utf8")

const field = (style: string) =>
  `import SwiftUI\nstruct V: View {\n  @State var t = ""\n  var body: some View {\n    TextField("Name", text: $t).textFieldStyle(${style})\n  }\n}\n`
const toggle = (style: string) =>
  `import SwiftUI\nstruct V: View {\n  @State var on = false\n  var body: some View {\n    Toggle("On", isOn: $on).toggleStyle(${style})\n  }\n}\n`

interface Rule {
  id: string
  source: (style: string) => string
  bad: string[]
  good: string[]
}
const rules: Rule[] = [
  {
    id: "no_system_rounded_text_field_style",
    source: field,
    bad: [".roundedBorder"],
    good: [".burin", ".plain"],
  },
  {
    id: "no_system_toggle_style",
    source: toggle,
    bad: [".switch", ".checkbox", ".button", "SwitchToggleStyle()", "CheckboxToggleStyle()", "SwitchToggleStyle(tint: .red)"],
    good: [".burinSwitch", ".burinCheckbox", ".burinChip", ".automatic"],
  },
]

// Binary-independent control: the configured pattern itself must match the
// system styles and spare the Burin ones, so a runner without SwiftLint still
// exercises the rules.
for (const rule of rules) {
  const block = yml.slice(yml.indexOf(`  ${rule.id}:`))
  const pattern = /^\s+regex: '(.*)'$/m.exec(block)?.[1]
  assert.ok(pattern, `${rule.id} must declare a regex`)
  const re = new RegExp(pattern)
  for (const style of rule.bad) assert.ok(re.test(rule.source(style)), `${rule.id}: ${style} must match`)
  for (const style of rule.good) assert.ok(!re.test(rule.source(style)), `${rule.id}: ${style} must not match`)
}

if (spawnSync("swiftlint", ["version"]).error) {
  console.log("ok: rule patterns checked; SwiftLint binary absent, integration cases skipped")
  process.exit(0)
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "swiftlint-control-style-"))
try {
  const write = (rel: string, body: string) => {
    const file = path.join(tmp, rel)
    fs.mkdirSync(path.dirname(file), { recursive: true })
    fs.writeFileSync(file, body)
    return file
  }
  const flagged = (file: string, id: string) => {
    const out = spawnSync("swiftlint", ["lint", "--strict", "--no-cache", "--config", config, "--reporter", "json", file], {
      cwd: tmp,
      encoding: "utf8",
    })
    return (JSON.parse(out.stdout || "[]") as { rule_id: string }[]).some((v) => v.rule_id === id)
  }
  for (const rule of rules) {
    for (const style of rule.bad) {
      assert.ok(
        flagged(write("Sources/BurinApp/Views/Bad.swift", rule.source(style)), rule.id),
        `${rule.id}: ${style} must be flagged in view code`,
      )
    }
    for (const style of rule.good) {
      assert.ok(
        !flagged(write("Sources/BurinApp/Views/Good.swift", rule.source(style)), rule.id),
        `${rule.id}: ${style} must not be flagged`,
      )
    }
    assert.ok(
      !flagged(write("Sources/BurinApp/Config/DesignSystem/Owner.swift", rule.source(rule.bad[0])), rule.id),
      `${rule.id}: the design system may use the system style`,
    )
  }
  console.log("ok: swiftlint control-style rules flag system text field and toggle styles outside the design system")
} finally {
  fs.rmSync(tmp, { recursive: true, force: true })
}
