#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Negative control for scripts/check-chat-buttons.ts: each bad shape must be
// flagged and each good shape must pass, so the check cannot pass vacuously.

import assert from "node:assert/strict"
import { scan } from "../check-chat-buttons.ts"

const view = (body: string) => `import SwiftUI\nstruct V: View {\n  var body: some View {\n${body}\n  }\n}\n`
const hits = (body: string) => scan("Sources/BurinApp/Views/Conversation/V.swift", view(body))

const bad: Record<string, string> = {
  "bare title button": `    Button("Go") { go() }`,
  "bare label button": `    Button(action: go) {\n      Label("Go", systemImage: "play")\n    }`,
  "system borderless": `    Button("Go") { go() }\n      .buttonStyle(.borderless)`,
  "system bordered": `    Button("Go") { go() }\n      .buttonStyle(.bordered)`,
  "PlainButtonStyle value": `    Button("Go") { go() }\n      .buttonStyle(PlainButtonStyle())`,
  "style on a later modifier line": `    Button("Go") { go() }\n      .help("x")\n      .disabled(false)`,
  "truncating action label": `    Button(action: go) {\n      Text("Approve everything").lineLimit(1)\n    }\n    .buttonStyle(.burinPrimary)`,
  "middle truncation": `    Button(action: go) {\n      Text("Approve").truncationMode(.middle)\n    }\n    .buttonStyle(.burinStandard)`,
  "button after a styled one": `    Button("A") { a() }.buttonStyle(.burinStandard)\n    Button("B") { b() }`,
}
for (const [name, body] of Object.entries(bad)) {
  assert.ok(hits(body).length > 0, `${name} must be flagged`)
}

const good: Record<string, string> = {
  "burin standard": `    Button("Go") { go() }\n      .buttonStyle(.burinStandard)\n      .disabled(false)`,
  "burin destructive with role": `    Button(role: .destructive, action: go) { Label("Discard", systemImage: "xmark") }\n      .buttonStyle(.burinDestructive)`,
  "plain icon row": `    Button(action: go) { Image(systemName: "xmark") }\n      .buttonStyle(.plain)\n      .plainButtonHover()`,
  "compact style value": `    Button("Go") { go() }\n      .buttonStyle(BurinCompactButtonStyle())`,
  "menu item": `    Menu("More") {\n      Button("Copy") { copy() }\n      Button("Delete", role: .destructive) { del() }\n    }`,
  "context menu item": `    Text("x").contextMenu {\n      Button("Copy") { copy() }\n    }`,
  "alert action": `    Text("x").alert("t", isPresented: $p) {\n      Button("OK") { ok() }\n    }`,
  "menu-only helper": `    // menu-item-ok: placed inside a Menu\n    Button("Copy") { copy() }`,
  "plain data row may truncate": `    Button(action: go) {\n      Text(path).lineLimit(1).truncationMode(.middle)\n    }\n    .buttonStyle(.plain)`,
  "burin label that cannot truncate": `    Button(action: go) {\n      Label("Approve", systemImage: "play").fixedSize()\n    }\n    .buttonStyle(.burinPrimary)`,
  "ButtonStyle type and word 'Button' in a string": `    Text("Button(")\n    Toggle("On", isOn: $on).toggleStyle(.burinChip)`,
  "isButton trait": `    Text("x").accessibilityAddTraits(.isButton)`,
}
for (const [name, body] of Object.entries(good)) {
  const found = hits(body)
  assert.deepEqual(found, [], `${name} must pass: ${found.join("; ")}`)
}

// Studio text never truncates, whatever draws it; a TextField may grow over a range.
const studio = (body: string) => scan("Sources/BurinApp/Views/Sidebar/StudioReplayPanel.swift", view(body))
for (const body of [`    Text(name).lineLimit(1)`, `    Text(path).truncationMode(.middle)`, `    Text(x)\n      .lineLimit(2)`]) {
  assert.ok(studio(body).length > 0, `studio truncation must be flagged: ${body}`)
}
for (const body of [`    TextField("Task", text: $t, axis: .vertical).lineLimit(1...4)`, `    Text(x) // .lineLimit(1) was here`, `    Text(x).fixedSize(horizontal: false, vertical: true)`]) {
  assert.deepEqual(studio(body), [], `studio shape must pass: ${body}`)
}
assert.deepEqual(hits(`    Text(path).lineLimit(1)`), [], "outside Studio a data label may truncate")

console.log("ok: check-chat-buttons flags every bad shape and passes every good one")
