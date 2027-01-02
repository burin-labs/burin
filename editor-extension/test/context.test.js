const assert = require("node:assert/strict")
const test = require("node:test")

const {
  collectEditorContext,
  formatContextPrompt,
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

test("formats the file and the selection as a prompt", () => {
  const prompt = formatContextPrompt(collectEditorContext(fakeHost()))

  assert.match(prompt, /Current file: src\/app\.ts/)
  assert.match(prompt, /const selected = true/)
})

test("quotes terminal tasks for a POSIX shell", () => {
  assert.equal(shellQuote("it's selected"), "'it'\\''s selected'")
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
