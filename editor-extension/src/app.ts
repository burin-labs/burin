import path from "node:path"

import {
  BurinLocalApiClient,
  type ApiPermissionRequest,
  type ApiSession,
  type ApiWorkflowTriggerRun,
} from "./client"
import {
  collectEditorContext,
  contextMessage,
  formatContextPrompt,
  readConfig,
  shellQuote,
} from "./context"
import type {
  BurinExtensionConfig,
  BurinExtensionHost,
  Disposable,
  HostQuickPickItem,
  HostStatusBarItem,
} from "./types"

export const BURIN_COMMANDS = [
  "burin.startOrAttach",
  "burin.newSession",
  "burin.attachSession",
  "burin.sendSelectedContext",
  "burin.approveRequest",
  "burin.denyRequest",
  "burin.copySessionLink",
  "burin.shareSession",
  "burin.exportSession",
  "burin.showWorkflowTriggerRuns",
  "burin.openNative",
  "burin.refreshStatus",
] as const

interface SessionPick extends HostQuickPickItem {
  sessionId: string | null
}

interface PermissionPick extends HostQuickPickItem {
  requestId: string
}

interface WorkflowTriggerRunPick extends HostQuickPickItem {
  run: ApiWorkflowTriggerRun
}

interface ExtensionState {
  activeSessionId: string | null
}

export function activateBurinExtension(host: BurinExtensionHost): Disposable {
  const disposables: Disposable[] = []
  let state: ExtensionState = { activeSessionId: null }
  let scope = ""
  const currentState = (): ExtensionState => {
    const config = readConfig(host)
    const nextScope = JSON.stringify([
      config.serverUrl,
      config.serverToken,
      host.workspace.workspaceFolders?.[0]?.uri.fsPath,
    ])
    if (scope !== nextScope) {
      // In-flight commands retain their old scope's state.
      state = { activeSessionId: null }
      scope = nextScope
    }
    return state
  }
  const status = host.window.createStatusBarItem()
  status.command = "burin.refreshStatus"
  disposables.push(status)

  const register = (
    command: (typeof BURIN_COMMANDS)[number],
    callback: (state: ExtensionState) => Promise<void>,
  ): void => {
    disposables.push(
      host.commands.registerCommand(command, () =>
        callback(currentState()).catch((error: unknown) => showError(host, error)),
      ),
    )
  }

  register("burin.startOrAttach", (state) => startOrAttach(host, state))
  register("burin.newSession", (state) => newSession(host, state))
  register("burin.attachSession", (state) => attachSession(host, state))
  register("burin.sendSelectedContext", (state) => sendSelectedContext(host, state))
  register("burin.approveRequest", (state) => answerPermission(host, state, true))
  register("burin.denyRequest", (state) => answerPermission(host, state, false))
  register("burin.copySessionLink", (state) => copySessionLink(host, state))
  register("burin.shareSession", (state) => shareSession(host, state))
  register("burin.exportSession", (state) => exportSession(host, state))
  register("burin.showWorkflowTriggerRuns", () => showWorkflowTriggerRuns(host))
  register("burin.openNative", (state) => openNative(host, state))
  register("burin.refreshStatus", (state) => refreshStatus(host, state, status))

  status.show()
  void refreshStatus(host, currentState(), status)

  const intervalSeconds = readConfig(host).statusPollIntervalSeconds
  if (intervalSeconds > 0) {
    const interval = host.setInterval(() => {
      void refreshStatus(host, currentState(), status)
    }, intervalSeconds * 1000)
    disposables.push({ dispose: () => host.clearInterval(interval) })
  }

  return {
    dispose() {
      for (const disposable of [...disposables].reverse()) {
        disposable.dispose()
      }
    },
  }
}

async function startOrAttach(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const config = readConfig(host)
  const client = clientFor(config)
  if (!(await isApiReachable(client))) {
    startTerminal(host, config)
    return
  }
  const workspace = await ensureWorkspace(host, client)
  const sessions = await client.listSessions(workspace.id)
  if (sessions.length === 0) {
    await newSession(host, state)
    return
  }
  await attachSession(host, state, sessions)
}

async function newSession(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const config = readConfig(host)
  const client = clientFor(config)
  if (!(await isApiReachable(client))) {
    startTerminal(host, config)
    return
  }
  const workspace = await ensureWorkspace(host, client)
  const context = collectEditorContext(host, config)
  const session = await client.createSession({
    workspaceId: workspace.id,
    initialMessages: [contextMessage(context)],
  })
  state.activeSessionId = session.id
  await host.window.showInformationMessage(
    host.l10n.t("Burin session {0} created.", shortId(session.id)),
  )
}

async function attachSession(
  host: BurinExtensionHost,
  state: ExtensionState,
  knownSessions?: ApiSession[],
): Promise<void> {
  const config = readConfig(host)
  const client = clientFor(config)
  const workspace = await ensureWorkspace(host, client)
  const sessions = knownSessions ?? (await client.listSessions(workspace.id))
  const picks: SessionPick[] = [
    {
      label: host.l10n.t("New Burin session"),
      description: workspace.root,
      sessionId: null,
    },
    ...sessions.map((session) => sessionPick(host, session)),
  ]
  const picked = await host.window.showQuickPick(picks, {
    placeHolder: host.l10n.t("Choose a Burin session to attach."),
  })
  if (!picked) {
    return
  }
  if (!picked.sessionId) {
    await newSession(host, state)
    return
  }
  state.activeSessionId = picked.sessionId
  await host.window.showInformationMessage(
    host.l10n.t("Attached to Burin session {0}.", shortId(picked.sessionId)),
  )
}

async function sendSelectedContext(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const config = readConfig(host)
  const context = collectEditorContext(host, config)
  const client = clientFor(config)
  if (!(await isApiReachable(client))) {
    startTerminal(host, config, formatContextPrompt(context))
    return
  }
  const sessionId = await ensureSession(host, client, state)
  await client.submitSessionTask(sessionId, contextMessage(context))
  await host.window.showInformationMessage(
    host.l10n.t("Sent editor context to Burin session {0}.", shortId(sessionId)),
  )
}

async function answerPermission(
  host: BurinExtensionHost,
  state: ExtensionState,
  approved: boolean,
): Promise<void> {
  const config = readConfig(host)
  const client = clientFor(config)
  const pending = (await client.listPermissionRequests(state.activeSessionId ?? undefined)).filter(
    (request) => request.status === "pending",
  )
  if (pending.length === 0) {
    await host.window.showInformationMessage(host.l10n.t("No pending Burin permission requests."))
    return
  }
  const picked = await host.window.showQuickPick(
    pending.map((request) => permissionPick(host, request)),
    {
      placeHolder: approved
        ? host.l10n.t("Approve a Burin request.")
        : host.l10n.t("Deny a Burin request."),
    },
  )
  if (!picked) {
    return
  }
  const reason = approved
    ? undefined
    : await host.window.showInputBox({
        prompt: host.l10n.t("Reason for denying this Burin request"),
        placeHolder: host.l10n.t("Optional"),
      })
  if (!approved && reason === undefined) {
    return
  }
  await client.respondPermissionRequest({
    requestId: picked.requestId,
    approved,
    reason,
  })
  await host.window.showInformationMessage(
    approved
      ? host.l10n.t("Approved Burin request {0}.", shortId(picked.requestId))
      : host.l10n.t("Denied Burin request {0}.", shortId(picked.requestId)),
  )
}

async function copySessionLink(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const sessionId = await requireSessionId(host, state)
  const config = readConfig(host)
  await host.env.clipboard.writeText(sessionUri(config, sessionId))
  await host.window.showInformationMessage(
    host.l10n.t("Copied Burin session {0} link.", shortId(sessionId)),
  )
}

async function shareSession(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const sessionId = await requireSessionId(host, state)
  const config = readConfig(host)
  const context = collectEditorContext(host, config)
  await host.env.clipboard.writeText(
    JSON.stringify(
      {
        schema_version: 1,
        kind: "burin_session_locator",
        session_id: sessionId,
        server_url: config.serverUrl,
        workspace_root: context.workspaceRoot,
        uri: sessionUri(config, sessionId),
      },
      null,
      2,
    ),
  )
  await host.window.showInformationMessage(
    host.l10n.t("Copied Burin session {0} locator.", shortId(sessionId)),
  )
}

async function exportSession(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const sessionId = await requireSessionId(host, state)
  if (!host.window.showSaveDialog || !host.workspace.fs?.writeFile) {
    await host.window.showWarningMessage(
      host.l10n.t("This editor host does not expose file-save APIs."),
    )
    return
  }
  const config = readConfig(host)
  const workspaceRoot = host.workspace.workspaceFolders?.[0]?.uri.fsPath
  const defaultUri = host.Uri.file?.(
    workspaceRoot
      ? path.join(workspaceRoot, `burin-session-${sessionId}.json`)
      : path.resolve(`burin-session-${sessionId}.json`),
  )
  const target = await host.window.showSaveDialog({
    defaultUri,
    filters: {
      JSON: ["json"],
    },
  })
  if (!target) {
    return
  }
  const exported = await clientFor(config).exportSession(sessionId)
  const bytes = new TextEncoder().encode(`${JSON.stringify(exported, null, 2)}\n`)
  await host.workspace.fs.writeFile(target, bytes)
  await host.window.showInformationMessage(
    host.l10n.t("Exported Burin session {0}.", shortId(sessionId)),
  )
}

async function showWorkflowTriggerRuns(host: BurinExtensionHost): Promise<void> {
  const config = readConfig(host)
  const client = clientFor(config)
  if (!(await isApiReachable(client))) {
    startTerminal(host, config)
    return
  }
  const runs = await client.listWorkflowTriggerRuns()
  if (runs.length === 0) {
    await host.window.showInformationMessage(host.l10n.t("No recent Burin workflow trigger runs."))
    return
  }
  const picked = await host.window.showQuickPick(
    runs.map((run) => workflowTriggerRunPick(host, run)),
    {
      placeHolder: host.l10n.t("Choose a Burin workflow trigger run."),
    },
  )
  if (!picked) {
    return
  }
  await host.env.clipboard.writeText(`${JSON.stringify(picked.run, null, 2)}\n`)
  await host.window.showInformationMessage(
    host.l10n.t("Copied trigger run {0}.", shortId(picked.run.id)),
  )
}

async function openNative(host: BurinExtensionHost, state: ExtensionState): Promise<void> {
  const config = readConfig(host)
  const sessionId = state.activeSessionId
  const context = collectEditorContext(host, config)
  const url = new URL(`${config.nativeUriScheme}://open`)
  if (context.workspaceRoot) {
    url.searchParams.set("workspace", context.workspaceRoot)
  }
  if (sessionId) {
    url.searchParams.set("session", sessionId)
  }
  const opened = await host.env.openExternal(host.Uri.parse(url.toString()))
  if (!opened) {
    await host.window.showWarningMessage(host.l10n.t("Could not open the Burin Code native app."))
  }
}

async function refreshStatus(
  host: BurinExtensionHost,
  state: ExtensionState,
  status: HostStatusBarItem,
): Promise<void> {
  const config = readConfig(host)
  const client = clientFor(config)
  try {
    await client.health()
    const pending = await client.listPermissionRequests(state.activeSessionId ?? undefined)
    const pendingCount = pending.filter((request) => request.status === "pending").length
    const sessionText = state.activeSessionId ? ` ${shortId(state.activeSessionId)}` : ""
    status.text =
      pendingCount > 0
        ? `$(warning) Burin${sessionText} ${String(pendingCount)}`
        : `$(hubot) Burin${sessionText}`
    status.tooltip =
      pendingCount > 0
        ? host.l10n.t("{0} pending Burin permission request(s).", pendingCount)
        : host.l10n.t("Connected to {0}.", config.serverUrl)
  } catch {
    status.text = "$(terminal) Burin"
    status.tooltip = host.l10n.t(
      "Burin local API is offline. Commands will use the integrated terminal fallback.",
    )
  }
}

async function ensureSession(
  host: BurinExtensionHost,
  client: BurinLocalApiClient,
  state: ExtensionState,
): Promise<string> {
  if (state.activeSessionId) {
    return state.activeSessionId
  }
  const workspace = await ensureWorkspace(host, client)
  const session = await client.createSession({
    workspaceId: workspace.id,
  })
  state.activeSessionId = session.id
  return session.id
}

async function ensureWorkspace(
  host: BurinExtensionHost,
  client: BurinLocalApiClient,
): Promise<{ id: string; root: string }> {
  const root = host.workspace.workspaceFolders?.[0]?.uri.fsPath
  if (!root) {
    throw new Error(host.l10n.t("Open a workspace folder before starting a Burin session."))
  }
  const workspaces = await client.listWorkspaces()
  const existing = workspaces.find((workspace) => workspace.root === root)
  const workspace =
    existing ??
    (await client.createWorkspace({
      name: path.basename(root) || "workspace",
      root,
    }))
  return { id: workspace.id, root: workspace.root }
}

async function requireSessionId(host: BurinExtensionHost, state: ExtensionState): Promise<string> {
  if (!state.activeSessionId) {
    await attachSession(host, state)
  }
  if (!state.activeSessionId) {
    throw new Error(host.l10n.t("No Burin session is active."))
  }
  return state.activeSessionId
}

function clientFor(config: BurinExtensionConfig): BurinLocalApiClient {
  return new BurinLocalApiClient({
    baseUrl: config.serverUrl,
    token: config.serverToken,
  })
}

async function isApiReachable(client: BurinLocalApiClient): Promise<boolean> {
  try {
    await client.health()
    return true
  } catch {
    return false
  }
}

function startTerminal(
  host: BurinExtensionHost,
  config: BurinExtensionConfig,
  task?: string,
): void {
  const cwd = host.workspace.workspaceFolders?.[0]?.uri.fsPath
  const terminal = host.window.createTerminal({ name: "Burin", cwd })
  terminal.show()
  const command = task
    ? `${headlessFallbackCommand(config.command)} agent --task ${shellQuote(task)}`
    : config.command
  terminal.sendText(command)
}

// The non-interactive eval surface is the `headless` subcommand of the single
// `burin` binary (#3960), not a separate `burin-headless` binary — so append the
// subcommand to whatever `burin` command the config resolves to.
export function headlessFallbackCommand(command: string): string {
  if (command === "burin" || command.endsWith("/burin") || command.endsWith("\\burin.exe")) {
    return `${command} headless`
  }
  return command
}

function sessionPick(host: BurinExtensionHost, session: ApiSession): SessionPick {
  return {
    label: shortId(session.id),
    description: session.state ?? host.l10n.t("session"),
    detail: session.summary ?? session.id,
    sessionId: session.id,
  }
}

function permissionPick(host: BurinExtensionHost, request: ApiPermissionRequest): PermissionPick {
  return {
    label: shortId(request.id),
    description: request.task_id ?? request.session_id ?? host.l10n.t("permission request"),
    detail: describePermission(host, request),
    requestId: request.id,
  }
}

function workflowTriggerRunPick(
  host: BurinExtensionHost,
  run: ApiWorkflowTriggerRun,
): WorkflowTriggerRunPick {
  const trigger = run.trigger_id ?? run.binding_key ?? host.l10n.t("workflow trigger")
  const status = run.status ?? host.l10n.t("unknown")
  const detail = [run.target_uri, run.error, occurredAt(run.occurred_at_ms)]
    .filter((part): part is string => Boolean(part))
    .join(" | ")
  return {
    label: shortId(run.id),
    description: `${status} ${trigger}`,
    detail,
    run,
  }
}

function occurredAt(occurredAtMs: number | undefined): string | undefined {
  if (occurredAtMs === undefined) {
    return undefined
  }
  return new Date(occurredAtMs).toISOString()
}

function describePermission(host: BurinExtensionHost, request: ApiPermissionRequest): string {
  const action = request.action ?? request.request
  if (typeof action === "string") {
    return action
  }
  return action ? JSON.stringify(action) : host.l10n.t("permission request")
}

function sessionUri(config: BurinExtensionConfig, sessionId: string): string {
  const url = new URL(`${config.nativeUriScheme}://session/${encodeURIComponent(sessionId)}`)
  url.searchParams.set("server", config.serverUrl)
  return url.toString()
}

function shortId(id: string): string {
  return id.length > 12 ? id.slice(0, 12) : id
}

async function showError(host: BurinExtensionHost, error: unknown): Promise<void> {
  const message = error instanceof Error ? error.message : String(error)
  await host.window.showErrorMessage(message)
}
