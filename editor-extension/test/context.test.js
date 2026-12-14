const assert = require("node:assert/strict")
const test = require("node:test")

const {
  collectEditorContext,
  contextAsJson,
  contextMessage,
  formatContextPrompt,
  readConfig,
  shellQuote,
} = require("../out/context.js")

function fakeHost() {
  const workspaceRoot = "/repo"
  const selection = {
    isEmpty: false,
    start: { line: 4, character: 2 },
    end: { line: 6, character: 8 },
  }
  const activeTextEditor = {
    selection,
    document: {
      uri: { fsPath: "/repo/src/app.ts", toString: () => "file:///repo/src/app.ts" },
      fileName: "/repo/src/app.ts",
      languageId: "typescript",
      getText: (range) => {
        assert.equal(range, selection)
        return "const selected = true"
      },
    },
  }
  return {
    workspace: {
      workspaceFolders: [
        {
          name: "repo",
          uri: { fsPath: workspaceRoot, toString: () => "file:///repo" },
        },
      ],
      getConfiguration: () => ({
        get: (_key, fallback) => fallback,
      }),
    },
    window: {
      activeTextEditor,
      visibleTextEditors: [
        activeTextEditor,
        {
          selection: {
            isEmpty: true,
            start: { line: 0, character: 0 },
            end: { line: 0, character: 0 },
          },
          document: {
            uri: { fsPath: "/repo/README.md", toString: () => "file:///repo/README.md" },
            fileName: "/repo/README.md",
            languageId: "markdown",
            getText: () => "",
          },
        },
      ],
    },
  }
}

test("collects current file, selected text, and visible tab paths", () => {
  const context = collectEditorContext(fakeHost())

  assert.equal(context.workspaceRoot, "/repo")
  assert.equal(context.currentFileRelative, "src/app.ts")
  assert.equal(context.languageId, "typescript")
  assert.deepEqual(context.visibleFiles, ["README.md"])
  assert.deepEqual(context.selection, {
    text: "const selected = true",
    range: {
      start: { line: 5, character: 3 },
      end: { line: 7, character: 9 },
    },
  })
})

test("formats context as Harn Agents API message parts", () => {
  const context = collectEditorContext(fakeHost())
  const prompt = formatContextPrompt(context)
  const message = contextMessage(context)
  const json = contextAsJson(context)

  assert.match(prompt, /Current file: src\/app\.ts/)
  assert.match(prompt, /const selected = true/)
  assert.equal(message.role, "user")
  assert.equal(message.parts[0].type, "text")
  assert.equal(message.parts[1].type, "json")
  assert.equal(message.parts[1].value.editor_context.current_file_relative, "src/app.ts")
  assert.equal(json.selection.text, "const selected = true")
})

test("quotes terminal fallback tasks for a POSIX shell", () => {
  assert.equal(shellQuote("it's selected"), "'it'\\''s selected'")
})

test("defaults to the local agent server loopback port", () => {
  const config = readConfig(fakeHost())

  assert.equal(config.serverUrl, "http://127.0.0.1:8787")
})

test("falls back when status poll interval config is not finite", () => {
  const host = fakeHost()
  host.workspace.getConfiguration = () => ({
    get: (key, fallback) => (key === "statusPollIntervalSeconds" ? "nope" : fallback),
  })

  const config = readConfig(host)

  assert.equal(config.statusPollIntervalSeconds, 15)
})

test("keeps workspace-relative paths that start with two dots", () => {
  const host = fakeHost()
  const selection = {
    isEmpty: true,
    start: { line: 0, character: 0 },
    end: { line: 0, character: 0 },
  }
  const editor = {
    selection,
    document: {
      uri: {
        fsPath: "/repo/..cache/state.json",
        toString: () => "file:///repo/..cache/state.json",
      },
      fileName: "/repo/..cache/state.json",
      languageId: "json",
      getText: () => "",
    },
  }
  host.window.activeTextEditor = editor
  host.window.visibleTextEditors = [editor]

  const context = collectEditorContext(host)

  assert.equal(context.currentFileRelative, "..cache/state.json")
})

test("fences a selection that itself contains a code fence", () => {
  const context = collectEditorContext(fakeHost())
  context.selection = { ...context.selection, text: "a\n```\nb" }
  const prompt = formatContextPrompt(context)

  assert.match(prompt, /\n````\na\n```\nb\n````$/)
})
