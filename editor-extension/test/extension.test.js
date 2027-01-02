const assert = require("node:assert/strict")
const test = require("node:test")

const { activateBurinExtension, headlessCommand } = require("../out/app.js")
const manifest = require("../package.json")

function fakeHost() {
  const registered = new Map()
  const terminals = []
  return {
    registered,
    terminals,
    host: {
      l10n: { t: (message) => message },
      commands: {
        registerCommand(command, callback) {
          registered.set(command, callback)
          return { dispose: () => registered.delete(command) }
        },
      },
      window: {
        activeTextEditor: undefined,
        visibleTextEditors: [],
        createTerminal(options) {
          const terminal = { options, shown: false, sent: [] }
          terminals.push(terminal)
          return {
            show: () => (terminal.shown = true),
            sendText: (text) => terminal.sent.push(text),
          }
        },
        showWarningMessage: async () => undefined,
      },
      workspace: {
        workspaceFolders: [
          { name: "repo", uri: { fsPath: "/repo", toString: () => "file:///repo" } },
        ],
        getConfiguration: () => ({ get: (_key, fallback) => fallback }),
      },
      env: { openExternal: async () => true },
      Uri: { parse: (value) => ({ toString: () => value }) },
    },
  }
}

test("every command in the manifest is registered, and no other", () => {
  const fixture = fakeHost()
  const extension = activateBurinExtension(fixture.host)
  const declared = manifest.contributes.commands.map(({ command }) => command)
  assert.deepEqual([...fixture.registered.keys()].sort(), declared.sort())
  extension.dispose()
  assert.equal(fixture.registered.size, 0)
})

test("the terminal command opens Burin in the workspace folder", () => {
  const fixture = fakeHost()
  activateBurinExtension(fixture.host)
  fixture.registered.get("burin.openTerminal")()
  assert.deepEqual(fixture.terminals, [
    { options: { name: "Burin", cwd: "/repo" }, shown: true, sent: ["burin"] },
  ])
})

test("the context command runs one quoted task in the terminal", () => {
  const fixture = fakeHost()
  fixture.host.window.activeTextEditor = {
    selection: {
      isEmpty: false,
      start: { line: 0, character: 0 },
      end: { line: 0, character: 4 },
    },
    document: {
      uri: { fsPath: "/repo/a.md", toString: () => "file:///repo/a.md" },
      fileName: "/repo/a.md",
      languageId: "markdown",
      getText: () => "it's",
    },
  }
  activateBurinExtension(fixture.host)
  fixture.registered.get("burin.sendSelectedContext")()
  assert.equal(fixture.terminals.length, 1)
  const [sent] = fixture.terminals[0].sent
  assert.match(sent, /^burin headless agent --task 'Editor context from Burin extension:\n/)
  assert.match(sent, /\nCurrent file: a\.md\n/)
  assert.match(sent, /\nit'\\''s\n```'$/)
})

test("a task runs through the headless subcommand of burin", () => {
  assert.equal(headlessCommand("burin"), "burin headless")
  assert.equal(headlessCommand("/opt/burin/bin/burin"), "/opt/burin/bin/burin headless")
  assert.equal(headlessCommand("C:\\tools\\burin.exe"), "C:\\tools\\burin.exe headless")
  assert.equal(headlessCommand("custom-cli"), "custom-cli")
})

test("Open in Native App sends the link that the Mac app's own test reads", async () => {
  const { folder, link } = require("./open-native-link.json")
  const fixture = fakeHost()
  fixture.host.workspace.workspaceFolders[0].uri.fsPath = folder
  const opened = []
  fixture.host.env.openExternal = async (uri) => opened.push(uri.toString())
  activateBurinExtension(fixture.host)
  await fixture.registered.get("burin.openNative")()
  assert.deepEqual(opened, [link])
})
