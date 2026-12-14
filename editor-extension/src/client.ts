import type { JsonObject, JsonValue } from "./types"
import { HARN_AGENTS_PROTOCOL_VERSION } from "./generated/harn-agents-api/protocol.gen"
import {
  createClient as createHarnAgentsClient,
  type Client as HarnAgentsClient,
} from "./generated/harn-agents-api/client"
import {
  createSession as createGeneratedSession,
  createWorkspace as createGeneratedWorkspace,
  getHealth,
  getSession as getGeneratedSession,
  listPermissionRequests as listGeneratedPermissionRequests,
  listSessionEvents,
  listSessionMessages,
  listSessions as listGeneratedSessions,
  listWorkspaces as listGeneratedWorkspaces,
  respondPermissionRequest as respondGeneratedPermissionRequest,
  submitSessionTask as submitGeneratedSessionTask,
} from "./generated/harn-agents-api/sdk.gen"
import type {
  Event as GeneratedEvent,
  Message,
  MessageInput,
  PermissionRequest,
} from "./generated/harn-agents-api/types.gen"

const PROTOCOL_HEADERS = {
  "Harn-Agents-Protocol-Version": HARN_AGENTS_PROTOCOL_VERSION,
} as const

export interface ApiWorkspace {
  id: string
  root: string
  name: string
}

export interface ApiSession {
  id: string
  workspace_id?: string
  state?: string
  summary?: string | null
}

export interface ApiTask {
  id: string
  session_id?: string
  status?: string
}

export type ApiPermissionRequest = Pick<
  PermissionRequest,
  "id" | "session_id" | "task_id" | "status" | "action" | "request"
>

export interface ApiWorkflowTriggerRun {
  id: string
  status?: string
  trigger_id?: string | null
  event_id?: string | null
  binding_key?: string | null
  attempt?: number | null
  handler_kind?: string | null
  target_uri?: string | null
  error?: string | null
  result?: JsonValue
  detail?: JsonValue
  action_graph?: JsonValue
  occurred_at_ms?: number
}

export interface BurinLocalApiClientOptions {
  baseUrl: string
  token?: string
  fetch?: typeof fetch
}

export class BurinLocalApiClient {
  private readonly baseUrl: string

  private readonly token: string

  private readonly fetchImpl: typeof fetch

  private readonly sdkClient: HarnAgentsClient

  public constructor(options: BurinLocalApiClientOptions) {
    const baseUrl = options.baseUrl.replace(/\/+$/, "")
    const token = options.token ?? ""
    const fetchImpl = options.fetch ?? fetch
    this.baseUrl = baseUrl
    this.token = token
    this.fetchImpl = fetchImpl
    this.sdkClient = createHarnAgentsClient({
      baseUrl,
      auth: token || undefined,
      fetch: fetchImpl,
    })
  }

  public async health(): Promise<JsonObject> {
    const result = await getHealth({ client: this.sdkClient })
    return jsonObject(unwrapGenerated(result))
  }

  public async listWorkspaces(): Promise<ApiWorkspace[]> {
    const response = unwrapGenerated(
      await listGeneratedWorkspaces({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        query: { limit: 100 },
      }),
    )
    return response.data
  }

  public async listSessionMessages(sessionId: string): Promise<Message[]> {
    const response = unwrapGenerated(
      await listSessionMessages({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        path: { session_id: sessionId },
        query: { limit: 500 },
      }),
    )
    return response.data
  }

  public async listSessionEvents(sessionId: string): Promise<GeneratedEvent[]> {
    const response = unwrapGenerated(
      await listSessionEvents({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        path: { session_id: sessionId },
        query: { limit: 500 },
      }),
    )
    return response.data
  }

  public async createWorkspace(input: { name: string; root: string }): Promise<ApiWorkspace> {
    return unwrapGenerated(
      await createGeneratedWorkspace({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        body: {
          name: input.name,
          root: input.root,
          metadata: {
            source: "burin-vscode-extension",
          },
        },
      }),
    )
  }

  public async listSessions(workspaceId?: string): Promise<ApiSession[]> {
    const response = unwrapGenerated(
      await listGeneratedSessions({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        query: {
          limit: 100,
          workspace_id: workspaceId,
        },
      }),
    )
    return response.data
  }

  public getSession(sessionId: string): Promise<ApiSession> {
    return unwrapGeneratedAsync(
      getGeneratedSession({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        path: { session_id: sessionId },
      }),
    )
  }

  public createSession(input: {
    workspaceId: string
    initialMessages?: MessageInput[]
  }): Promise<ApiSession> {
    return unwrapGeneratedAsync(
      createGeneratedSession({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        body: {
          workspace_id: input.workspaceId,
          initial_messages: input.initialMessages ?? [],
          metadata: {
            source: "burin-vscode-extension",
          },
        },
      }),
    )
  }

  public submitSessionTask(sessionId: string, message: MessageInput): Promise<ApiTask> {
    return unwrapGeneratedAsync(
      submitGeneratedSessionTask({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        path: { session_id: sessionId },
        body: {
          input: message,
          metadata: {
            source: "burin-vscode-extension",
          },
        },
      }),
    )
  }

  public async listPermissionRequests(sessionId?: string): Promise<ApiPermissionRequest[]> {
    const response = unwrapGenerated(
      await listGeneratedPermissionRequests({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        query: {
          limit: 100,
          session_id: sessionId,
        },
      }),
    )
    return response.data
  }

  public async respondPermissionRequest(input: {
    requestId: string
    approved: boolean
    reason?: string
  }): Promise<ApiPermissionRequest> {
    return unwrapGeneratedAsync(
      respondGeneratedPermissionRequest({
        client: this.sdkClient,
        headers: PROTOCOL_HEADERS,
        path: { request_id: input.requestId },
        body: {
          approved: input.approved,
          outcome: input.approved ? "approved" : "denied",
          reviewer: "vscode-extension",
          reason: input.reason ?? null,
          metadata: {
            source: "burin-vscode-extension",
          },
        },
      }),
    )
  }

  public async listWorkflowTriggerRuns(limit = 100): Promise<ApiWorkflowTriggerRun[]> {
    const url = new URL(`${this.baseUrl}/v1/workflow-trigger-runs`)
    url.searchParams.set("limit", String(limit))
    const response = await this.fetchImpl(url.toString(), {
      headers: this.rawHeaders(),
    })
    if (!response.ok) {
      throw new Error(apiErrorMessage(response.status, await responsePayload(response)))
    }
    const body: unknown = await response.json()
    return listResponseData(body).map(toWorkflowTriggerRun)
  }

  public async exportSession(sessionId: string): Promise<Record<string, unknown>> {
    const session = await this.getSession(sessionId)
    const messages = await this.listSessionMessages(sessionId)
    const events = await this.listSessionEvents(sessionId)
    return {
      schema_version: 1,
      source: "burin-vscode-extension",
      exported_at: new Date().toISOString(),
      session,
      messages,
      events,
    }
  }

  private rawHeaders(): Record<string, string> {
    const headers: Record<string, string> = { ...PROTOCOL_HEADERS }
    if (this.token) {
      headers.Authorization = `Bearer ${this.token}`
    }
    return headers
  }
}

interface GeneratedResult<T> {
  data?: T
  error?: unknown
  response?: Response
}

function unwrapGenerated<T>(result: GeneratedResult<T>): T {
  if (result.data !== undefined) {
    return result.data
  }
  throw new Error(apiErrorMessage(result.response?.status ?? 0, result.error))
}

async function unwrapGeneratedAsync<T>(result: Promise<GeneratedResult<T>>): Promise<T> {
  return unwrapGenerated(await result)
}

function apiErrorMessage(status: number, payload: unknown): string {
  if (isJsonObject(payload)) {
    const message = payload.message ?? payload.error
    if (typeof message === "string") {
      return `Burin local API returned ${String(status)}: ${message}`
    }
    if (isJsonObject(payload.error) && typeof payload.error.message === "string") {
      return `Burin local API returned ${String(status)}: ${payload.error.message}`
    }
  }
  return `Burin local API returned ${String(status)}`
}

async function responsePayload(response: Response): Promise<unknown> {
  try {
    const body: unknown = await response.json()
    return body
  } catch {
    return null
  }
}

function listResponseData(value: unknown): unknown[] {
  if (isJsonObject(value) && Array.isArray(value.data)) {
    return value.data
  }
  throw new Error("Burin local API returned an invalid list response.")
}

function toWorkflowTriggerRun(value: unknown): ApiWorkflowTriggerRun {
  if (!isJsonObject(value) || typeof value.id !== "string") {
    throw new Error("Burin local API returned an invalid workflow trigger run.")
  }
  return {
    id: value.id,
    status: optionalString(value.status),
    trigger_id: optionalNullableString(value.trigger_id),
    event_id: optionalNullableString(value.event_id),
    binding_key: optionalNullableString(value.binding_key),
    attempt: optionalNullableNumber(value.attempt),
    handler_kind: optionalNullableString(value.handler_kind),
    target_uri: optionalNullableString(value.target_uri),
    error: optionalNullableString(value.error),
    result: isJsonValue(value.result) ? value.result : undefined,
    detail: isJsonValue(value.detail) ? value.detail : undefined,
    action_graph: isJsonValue(value.action_graph) ? value.action_graph : undefined,
    occurred_at_ms: optionalNumber(value.occurred_at_ms),
  }
}

function optionalString(value: JsonValue | undefined): string | undefined {
  return typeof value === "string" ? value : undefined
}

function optionalNumber(value: JsonValue | undefined): number | undefined {
  return typeof value === "number" ? value : undefined
}

function optionalNullableString(value: JsonValue | undefined): string | null | undefined {
  if (value === null || typeof value === "string") {
    return value
  }
  return undefined
}

function optionalNullableNumber(value: JsonValue | undefined): number | null | undefined {
  if (value === null || typeof value === "number") {
    return value
  }
  return undefined
}

function jsonObject(value: unknown): JsonObject {
  return isJsonObject(value) ? value : { value: null }
}

function isJsonValue(value: unknown): value is JsonValue {
  if (value === null) {
    return true
  }
  if (["string", "number", "boolean"].includes(typeof value)) {
    return true
  }
  if (Array.isArray(value)) {
    return value.every(isJsonValue)
  }
  return isJsonObject(value)
}

function isJsonObject(value: unknown): value is JsonObject {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return false
  }
  return Object.values(value).every(isJsonValue)
}
