const assert = require("node:assert/strict")
const test = require("node:test")
const http = require("node:http")

const { activateBurinExtension, headlessFallbackCommand } = require("../out/app.js")

function fakeHost(options = {}) {
  const registered = new Map()
  const disposed = []
  const informationMessages = []
  const errorMessages = []
  const quickPicks = []
  let clipboardText = ""
  const status = {
    text: "",
    tooltip: undefined,
    command: undefined,
    show() {},
    dispose() {
      disposed.push("status")
    },
  }
  return {
    registered,
    disposed,
    host: {
      l10n: {
        t: options.translate ?? ((message, ...args) => message.replace(/\{(\d+)\}/g, (_, index) => String(args[Number(index)]))),
      },
      commands: {
        registerCommand(command, callback) {
          registered.set(command, callback)
          return {
            dispose() {
              disposed.push(command)
            },
          }
        },
      },
      window: {
        activeTextEditor: undefined,
        visibleTextEditors: [],
        createStatusBarItem() {
          return status
        },
        createTerminal() {
          return {
            sendText() {},
            show() {},
          }
        },
        showInformationMessage: async (message) => {
          informationMessages.push(message)
          return undefined
        },
        showWarningMessage: async () => undefined,
        showErrorMessage: async (message) => {
          errorMessages.push(message)
        },
        showInputBox: async () => undefined,
        showQuickPick: async (items) => {
          quickPicks.push(items)
          return options.pickQuickPick ? options.pickQuickPick(items) : undefined
        },
      },
      workspace: {
        workspaceFolders: [
          {
            name: "repo",
            uri: { fsPath: "/repo", toString: () => "file:///repo" },
          },
        ],
        getConfiguration: () => ({
          get(key, fallback) {
            if (key === "statusPollIntervalSeconds") {
              return 0
            }
            if (key === "serverUrl") return options.serverUrl ?? fallback
            if (key === "serverToken") return options.serverToken ?? fallback
            return fallback
          },
        }),
      },
      env: {
        clipboard: {
          writeText: async (value) => {
            clipboardText = value
          },
        },
        openExternal: async () => true,
      },
      Uri: {
        parse: (value) => ({ toString: () => value }),
      },
      setInterval() {
        throw new Error("polling disabled in this test")
      },
      clearInterval() {},
    },
    status,
    config: options,
    informationMessages,
    errorMessages,
    quickPicks,
    get clipboardText() {
      return clipboardText
    },
  }
}

async function withApi(route, run, options = {}) {
  const server = http.createServer(async (request, response) => {
    let body = ""
    for await (const chunk of request) body += chunk
    const payload = route(
      new URL(request.url, "http://localhost"),
      body ? JSON.parse(body) : null,
      request.headers,
    )
    response.writeHead(200, { "content-type": "application/json" })
    response.end(JSON.stringify(payload))
  })
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  const fixture = fakeHost({
    serverUrl: `http://127.0.0.1:${server.address().port}`,
    pickQuickPick: (items) => items.at(-1),
    ...options,
  })
  const extension = activateBurinExtension(fixture.host)
  try {
    await run(fixture)
  } finally {
    extension.dispose()
    await new Promise((resolve) => server.close(resolve))
  }
}

test("translated permission prompts preserve the denial control on the real command path", async () => {
  for (const locale of ["es", "fr", "de", "pt-br", "it", "ja", "ko", "zh-cn"]) {
    const messages = require(`../l10n/bundle.l10n.${locale}.json`)
    const decisions = []
    let prompt
    await withApi(
      (url, body) => {
        if (body) {
          decisions.push(body)
          return { id: "request", status: "denied" }
        }
        return url.pathname.endsWith("/permission-requests")
          ? { data: [{ id: "request", status: "pending" }], page: { has_more: false } }
          : {}
      },
      async (fixture) => {
        fixture.host.window.showInputBox = async (options) => { prompt = options; return "" }
        await fixture.registered.get("burin.denyRequest")()
        assert.equal(prompt.prompt, messages["Reason for denying this Burin request"], locale)
        assert.equal(prompt.placeHolder, messages.Optional, locale)
        assert.equal(decisions.length, 1, locale)
        assert.equal(decisions[0].outcome, "denied", locale)
        assert.deepEqual(fixture.errorMessages, [], locale)
        assert.equal(
          fixture.informationMessages.at(-1),
          messages["Denied Burin request {0}."].replace("{0}", "request"),
          locale,
        )
      },
      { translate: (message, ...args) => (messages[message] ?? message).replace(/\{(\d+)\}/g, (_, index) => String(args[Number(index)])) },
    )
  }
})

test("denial command preserves cancellation but accepts an empty reason", async () => {
  const decisions = []
  await withApi(
    (url, body) => {
      if (body) {
        decisions.push(body)
        return { id: "request", status: "denied" }
      }
      return url.pathname.endsWith("/permission-requests")
        ? { data: [{ id: "request", status: "pending" }], page: { has_more: false } }
        : {}
    },
    async (fixture) => {
      await fixture.registered.get("burin.denyRequest")()
      assert.equal(decisions.length, 0, "Escape must leave the request pending")
      fixture.host.window.showInputBox = async () => ""
      await fixture.registered.get("burin.denyRequest")()
      assert.equal(decisions.length, 1)
      assert.equal(decisions[0].outcome, "denied")
      assert.deepEqual(fixture.errorMessages, [])
    },
  )
})

test("context commands discard sessions when the API server or credentials change", async () => {
  const sessions = []
  const tasks = []
  await withApi(
    (url, body, headers) => {
      if (url.pathname.endsWith("/workspaces")) {
        return { data: [{ id: "workspace", root: "/repo" }], page: { has_more: false } }
      }
      if (url.pathname.endsWith("/sessions") && body) {
        const session = { ...body, id: `session-${sessions.length}` }
        sessions.push(session)
        return session
      }
      if (url.pathname.endsWith("/tasks") && body) {
        tasks.push({ path: url.pathname, authorization: headers.authorization, ...body })
        return { id: "task" }
      }
      return url.pathname.endsWith("/permission-requests")
        ? { data: [], page: { has_more: false } }
        : {}
    },
    async (fixture) => {
      await fixture.registered.get("burin.newSession")()
      fixture.config.serverUrl += "/alternate"
      await fixture.registered.get("burin.sendSelectedContext")()
      assert.equal(sessions.length, 2)
      assert.equal(tasks.length, 1)
      assert.equal(tasks[0].path, "/alternate/v1/sessions/session-1/tasks")
      fixture.config.serverToken = "test-account-token"
      await fixture.registered.get("burin.sendSelectedContext")()
      assert.equal(sessions.length, 3)
      assert.equal(tasks.length, 2)
      assert.equal(tasks[1].path, "/alternate/v1/sessions/session-2/tasks")
      assert.equal(tasks[1].authorization, "Bearer test-account-token")
      assert.deepEqual(fixture.errorMessages, [])
    },
  )
})

test("first selected-context command submits a task, then reuses its session", async () => {
  const tasks = []
  const sessions = []
  await withApi(
    (url, body) => {
      if (url.pathname.endsWith("/workspaces"))
        return { data: [{ id: "workspace", root: "/repo" }], page: { has_more: false } }
      if (url.pathname.endsWith("/sessions") && body) {
        sessions.push(body)
        return { id: "session" }
      }
      if (url.pathname.endsWith("/tasks") && body) {
        tasks.push(body)
        return { id: "task" }
      }
      return url.pathname.endsWith("/permission-requests")
        ? { data: [], page: { has_more: false } }
        : {}
    },
    async (fixture) => {
      await fixture.registered.get("burin.sendSelectedContext")()
      assert.equal(tasks.length, 1, "creating an idle session must not swallow the task")
      assert.match(tasks[0].input.parts[0].text, /Workspace: \/repo/)
      assert.equal(tasks[0].input.parts[1].visibility, "internal")
      await fixture.registered.get("burin.sendSelectedContext")()
      assert.equal(tasks.length, 2)
      assert.equal(sessions.length, 1)
      assert.deepEqual(fixture.errorMessages, [])
    },
  )
})

test("terminal task fallback uses the Rust headless binary", () => {
  assert.equal(headlessFallbackCommand("burin"), "burin headless")
  assert.equal(headlessFallbackCommand("/opt/burin/bin/burin"), "/opt/burin/bin/burin headless")
  assert.equal(headlessFallbackCommand("C:\\tools\\burin.exe"), "C:\\tools\\burin.exe headless")
  assert.equal(headlessFallbackCommand("custom-cli"), "custom-cli")
})

test("workflow trigger command lists and copies selected run", async () => {
  await withApi(
    (url) => {
      if (url.pathname.endsWith("/workflow-trigger-runs"))
        return {
          data: [
            {
              id: "workflow_trigger_run_1",
              status: "succeeded",
              trigger_id: "github.comment",
              occurred_at_ms: 2000,
            },
          ],
        }
      return url.pathname.endsWith("/permission-requests")
        ? { data: [], page: { has_more: false } }
        : {}
    },
    async (fixture) => {
      await fixture.registered.get("burin.showWorkflowTriggerRuns")()
      assert.equal(fixture.quickPicks.length, 1)
      assert.equal(fixture.quickPicks[0][0].description, "succeeded github.comment")
      assert.equal(JSON.parse(fixture.clipboardText).id, "workflow_trigger_run_1")

      assert.deepEqual(fixture.errorMessages, [])
    },
  )
})

test("Open in Native App sends the link that the Mac app's own test reads", async () => {
  const { folder, link } = require("./open-native-link.json")
  const fixture = fakeHost()
  fixture.host.workspace.workspaceFolders[0].uri.fsPath = folder
  const opened = []
  fixture.host.env.openExternal = async (uri) => opened.push(uri.toString())
  const extension = activateBurinExtension(fixture.host)
  await fixture.registered.get("burin.openNative")()
  extension.dispose()
  assert.deepEqual(opened, [link])
})
