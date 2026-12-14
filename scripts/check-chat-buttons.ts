// Fails when a chat or assistant view draws a button the Burin design system
// does not style, or a button label that can truncate.
//
// Scope: Sources/BurinApp/Views/{Conversation,Chat,Transcript}. Two rules:
//
//   1. Every `Button` carries `.buttonStyle(...)` of `.burin*`,
//      `BurinCompactButtonStyle(...)`, `BurinButtonStyle(...)` or `.plain` (a
//      chrome-free icon or row). No style, `.bordered*`, `.borderless` and
//      `.link` are the system chrome the design system replaces. A Button
//      inside a Menu, `.contextMenu`, `.alert`, `.confirmationDialog` or
//      `.swipeActions` renders natively on purpose and is exempt.
//   2. A Burin-styled (action) Button label never says `.lineLimit(1)` or
//      `.truncationMode(...)`: an action label that cannot fit must wrap, not
//      end in an ellipsis. Chrome-free `.plain` row buttons show data (a file
//      path, a prompt) and may truncate it.
//
//   3. In the Agent Studio views (STUDIO), no text says `.lineLimit(N)` or
//      `.truncationMode(...)` at all: Studio labels wrap or reflow, never end
//      in an ellipsis. A range such as `.lineLimit(1...4)` lets a TextField
//      grow and scroll, so it is allowed.
//
// A Button helper that is only ever placed inside a Menu carries `menu-item-ok`
// on or above its statement.
//
// The check parses the Button call, its trailing closures and the chained
// modifiers that follow, so it reads the same statement a reviewer reads.

import { execFileSync } from "node:child_process"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import path from "node:path"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const STUDIO = [
  "Sources/BurinApp/Views/Sidebar/RunCallInspector.swift",
  "Sources/BurinApp/Views/Sidebar/RunTimelineView.swift",
  "Sources/BurinApp/Views/Sidebar/StudioRecordPanel.swift",
  "Sources/BurinApp/Views/Sidebar/StudioReplayPanel.swift",
  "Sources/BurinApp/Views/Sidebar/StudioRunList.swift",
  "Sources/BurinApp/Views/Sidebar/TestbenchReplaySidebarView.swift",
]
const SCOPE = ["Sources/BurinApp/Views/Conversation/", "Sources/BurinApp/Views/Chat/", "Sources/BurinApp/Views/Transcript/"]
const TRUNCATES = /\.lineLimit\(\s*\d+\s*\)|\.truncationMode\(/
const BURIN_STYLE = /^\s*(\.burin\w*\b|BurinCompactButtonStyle\(|BurinButtonStyle\()/
// `.plain` is the sanctioned chrome-free style for icon, disclosure and row
// buttons; the system chrome (no style, `.bordered*`, `.borderless`, `.link`,
// `PlainButtonStyle()`) is what the design system replaces.
const PLAIN_STYLE = /^\s*\.plain\s*$/
// Menus, context menus, alerts and dialogs render their buttons natively on
// purpose: a Burin style would not apply there.
const NATIVE_HOSTS = /(?<![\w.])(?:Menu|\.contextMenu|\.alert|\.confirmationDialog|\.swipeActions)\b/g

const isWord = (c: string | undefined) => c !== undefined && /[A-Za-z0-9_]/.test(c)

// Index just past the string literal that starts at `i`.
function skipString(text: string, i: number): number {
  if (text.startsWith('"""', i)) {
    const end = text.indexOf('"""', i + 3)
    return end < 0 ? text.length : end + 3
  }
  let j = i + 1
  while (j < text.length && text[j] !== '"' && text[j] !== "\n") {
    if (text[j] === "\\") {
      if (text[j + 1] === "(") {
        j = skipBalanced(text, j + 1)
        continue
      }
      j++
    }
    j++
  }
  return j + 1
}

// Index just past the balanced group opened at `i` (one of ( [ {).
function skipBalanced(text: string, i: number): number {
  const open = text[i]
  const close = open === "(" ? ")" : open === "[" ? "]" : "}"
  let depth = 0
  let j = i
  while (j < text.length) {
    const c = text[j]
    if (c === '"') {
      j = skipString(text, j)
      continue
    }
    if (c === "/" && text[j + 1] === "/") {
      while (j < text.length && text[j] !== "\n") j++
      continue
    }
    if (c === "/" && text[j + 1] === "*") {
      const end = text.indexOf("*/", j + 2)
      j = end < 0 ? text.length : end + 2
      continue
    }
    if (c === open) depth++
    else if (c === close && --depth === 0) return j + 1
    j++
  }
  return text.length
}

// Skip whitespace and comments (a comment between chained modifiers is legal).
function skipTrivia(text: string, i: number): number {
  let j = i
  for (;;) {
    while (j < text.length && /\s/.test(text[j])) j++
    if (text[j] === "/" && text[j + 1] === "/") {
      while (j < text.length && text[j] !== "\n") j++
    } else if (text[j] === "/" && text[j + 1] === "*") {
      const end = text.indexOf("*/", j + 2)
      j = end < 0 ? text.length : end + 2
    } else return j
  }
}

interface ButtonSpan {
  native: boolean
  start: number
  end: number
  label: string
  styles: string[]
}

// Every Button expression in `text`: its call, trailing closures and modifiers.
export function buttons(text: string): ButtonSpan[] {
  const out: ButtonSpan[] = []
  const native: Array<[number, number]> = []
  for (const m of text.matchAll(NATIVE_HOSTS)) {
    let k = m.index + m[0].length
    for (;;) {
      k = skipTrivia(text, k)
      if (text[k] === "(") k = skipBalanced(text, k)
      else if (text[k] === "{") k = skipBalanced(text, k)
      else break
    }
    native.push([m.index, k])
  }
  let i = 0
  while (i < text.length) {
    const c = text[i]
    if (c === '"') {
      i = skipString(text, i)
      continue
    }
    if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++
      continue
    }
    if (c === "/" && text[i + 1] === "*") {
      const end = text.indexOf("*/", i + 2)
      i = end < 0 ? text.length : end + 2
      continue
    }
    if (!text.startsWith("Button", i) || isWord(text[i - 1]) || text[i - 1] === ".") {
      i++
      continue
    }
    let j = i + "Button".length
    if (isWord(text[j])) {
      i = j
      continue
    }
    if (text[j] === "<") {
      i = j
      continue
    }
    const callStart = j
    j = skipTrivia(text, j)
    if (text[j] !== "(" && text[j] !== "{") {
      i = callStart
      continue
    }
    // Declaration-like `Button {` in a type context never appears; a call does.
    const labelRanges: Array<[number, number]> = []
    if (text[j] === "(") {
      const argsEnd = skipBalanced(text, j)
      // The title or `label:` argument is part of the label text.
      labelRanges.push([j, argsEnd])
      j = argsEnd
    }
    // Trailing closures: `{ action } label: { ... }`, or `{ label }` after `action:`.
    for (;;) {
      const k = skipTrivia(text, j)
      if (text[k] === "{") {
        const end = skipBalanced(text, k)
        labelRanges.push([k, end])
        j = end
        continue
      }
      const m = /^[A-Za-z_]\w*\s*:\s*\{/.exec(text.slice(k, k + 40))
      if (m && !m[0].startsWith("self")) {
        const open = k + m[0].length - 1
        const end = skipBalanced(text, open)
        labelRanges.push([open, end])
        j = end
        continue
      }
      break
    }
    // Chained modifiers.
    const styles: string[] = []
    let end = j
    for (;;) {
      const k = skipTrivia(text, end)
      if (text[k] !== ".") break
      const name = /^\.(\w+)/.exec(text.slice(k, k + 80))
      if (!name) break
      let after = k + name[0].length
      if (text[after] === "(") after = skipBalanced(text, after)
      if (text[after] === " " && text[skipTrivia(text, after)] === "{") after = skipBalanced(text, skipTrivia(text, after))
      if (name[1] === "buttonStyle") {
        const open = text.indexOf("(", k)
        styles.push(text.slice(open + 1, after - 1))
      }
      end = after
    }
    out.push({
      native: native.some(([a, b]) => i > a && i < b),
      start: i,
      end,
      label: labelRanges.map(([a, b]) => text.slice(a, b)).join("\n"),
      styles,
    })
    // Buttons nest only inside labels, which are not interactive: continue after the call.
    i = callStart
  }
  return out
}

export function scan(file: string, text: string): string[] {
  const hits: string[] = []
  const lineOf = (index: number) => text.slice(0, index).split("\n").length
  if (STUDIO.includes(file)) {
    text.split("\n").forEach((line, index) => {
      const code = line.replace(/\/\/.*$/, "")
      if (TRUNCATES.test(code)) {
        hits.push(`${file}:${String(index + 1)}: Studio text can truncate (.lineLimit(N) / .truncationMode); let it wrap: ${line.trim()}`)
      }
    })
  }
  for (const b of buttons(text)) {
    const statement = text.slice(b.start, b.end)
    const where = `${file}:${String(lineOf(b.start))}`
    const first = statement.split("\n")[0].trim().slice(0, 100)
    const burin = b.styles.some((s) => BURIN_STYLE.test(s))
    const styled = burin || b.styles.some((s) => PLAIN_STYLE.test(s))
    const lineStart = text.lastIndexOf("\n", text.lastIndexOf("\n", b.start - 1) - 1)
    const marked = text.slice(lineStart + 1, b.end).includes("menu-item-ok")
    if (!b.native && !marked && !styled) {
      const have = b.styles.length === 0 ? "no .buttonStyle" : `.buttonStyle(${b.styles.join(", ")})`
      hits.push(`${where}: Button has ${have}; use .burinStandard / .burinPrimary / .burinDestructive, or .plain for a chrome-free icon or row: ${first}`)
    }
    if (burin && /\.lineLimit\(\s*1\s*\)|\.truncationMode\(/.test(b.label)) {
      hits.push(`${where}: Button label can truncate (.lineLimit(1) / .truncationMode); let it wrap: ${first}`)
    }
  }
  return hits
}

function main(): number {
  const files = execFileSync("git", ["ls-files", "-co", "--exclude-standard", "--", ...SCOPE.map((s) => `${s}*.swift`), ...STUDIO], {
    cwd: root,
    encoding: "utf8",
  })
    .split("\n")
    .filter(Boolean)
  const hits = files.flatMap((f) => scan(f, readFileSync(path.join(root, f), "utf8")))
  if (hits.length > 0) {
    console.error(`check-chat-buttons: ${String(hits.length)} violation(s)\n${hits.join("\n")}`)
    return 1
  }
  console.log(`check-chat-buttons: ${String(files.length)} files clean`)
  return 0
}

if (process.argv[1] === fileURLToPath(import.meta.url)) process.exit(main())
