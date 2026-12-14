import {isRecord} from "./gh.ts"
export interface McpConfigDocument {
  schemaVersion: number
  defaultEnabled: boolean
  mcpServers: Record<string, McpServerConfig>
  items: McpAllowlistItem[]
}

export interface McpServerConfig {
  command?: string
  args: string[]
  env: Record<string, string>
  transport?: string
  url?: string
  clientId?: string
  clientSecret?: string
  clientSecretId?: string
  scopes?: string
  auth?: McpServerAuth
  lazy?: boolean
  description?: string
  startupTimeoutMs?: number
}

export interface McpServerAuth {
  mode?: string
  clientId?: string
  clientSecretId?: string
  scopes?: string
}

export interface McpAllowlistItem {
  server: string
  kind: "tool" | "resource" | "prompt"
  name: string
  enabled: boolean
}

const currentSchemaVersion = 1

export function parseMcpConfigJSON(text: string, source: string): McpConfigDocument {
  return parseMcpConfigDocument(JSON.parse(text), source)
}

export function parseMcpConfigDocument(value: unknown, source: string): McpConfigDocument {
  const object = requireRecord(value, source)
  return {
    schemaVersion:
      optionalNumber(object.schemaVersion, `${source}.schemaVersion`) ?? currentSchemaVersion,
    defaultEnabled: optionalBoolean(object.defaultEnabled, `${source}.defaultEnabled`) ?? true,
    mcpServers: parseServerMap(object.mcpServers, `${source}.mcpServers`),
    items: optionalArray(object.items, `${source}.items`).map((item, index) =>
      parseAllowlistItem(item, `${source}.items[${index}]`),
    ),
  }
}

function parseServerMap(value: unknown, path: string): Record<string, McpServerConfig> {
  const raw = optionalRecord(value, path)
  const servers: Record<string, McpServerConfig> = {}
  for (const [name, server] of Object.entries(raw)) {
    servers[name] = parseServer(server, `${path}.${name}`)
  }
  return servers
}

function parseServer(value: unknown, path: string): McpServerConfig {
  const object = requireRecord(value, path)
  const auth = parseServerAuth(object.auth, `${path}.auth`)
  return {
    command: optionalString(object.command, `${path}.command`),
    args: optionalStringArray(object.args, `${path}.args`),
    env: optionalStringRecord(object.env, `${path}.env`),
    transport: optionalString(object.transport, `${path}.transport`),
    url: optionalString(object.url, `${path}.url`),
    clientId:
      auth.clientId ?? optionalStringFromKeys(object, path, ["clientId", "client_id", "client-id"]),
    clientSecret: optionalString(object.clientSecret, `${path}.clientSecret`),
    clientSecretId:
      auth.clientSecretId ??
      optionalStringFromKeys(object, path, [
        "clientSecretId",
        "client_secret_id",
        "client-secret-id",
        "clientSecretRef",
        "client_secret_ref",
      ]),
    scopes: auth.scopes ?? optionalStringFromKeys(object, path, ["scopes", "scope"]),
    auth: hasAuthFields(auth) ? auth : undefined,
    lazy: optionalBoolean(object.lazy, `${path}.lazy`),
    description: optionalString(object.description, `${path}.description`),
    startupTimeoutMs: optionalNumber(object.startupTimeoutMs, `${path}.startupTimeoutMs`),
  }
}

function parseServerAuth(value: unknown, path: string): McpServerAuth {
  const object = optionalRecord(value, path)
  return {
    mode: optionalString(object.mode, `${path}.mode`),
    clientId: optionalStringFromKeys(object, path, ["client_id", "clientId", "client-id"]),
    clientSecretId: optionalStringFromKeys(object, path, [
      "client_secret_id",
      "clientSecretId",
      "client-secret-id",
      "client_secret_ref",
      "clientSecretRef",
    ]),
    scopes: optionalStringFromKeys(object, path, ["scopes", "scope"]),
  }
}

function hasAuthFields(auth: McpServerAuth): boolean {
  return (
    auth.mode !== undefined ||
    auth.clientId !== undefined ||
    auth.clientSecretId !== undefined ||
    auth.scopes !== undefined
  )
}

function parseAllowlistItem(value: unknown, path: string): McpAllowlistItem {
  const object = requireRecord(value, path)
  const kind = requiredString(object.kind, `${path}.kind`)
  if (kind !== "tool" && kind !== "resource" && kind !== "prompt") {
    throw new Error(`${path}.kind must be tool, resource, or prompt`)
  }
  return {
    server: requiredString(object.server, `${path}.server`),
    kind,
    name: requiredString(object.name, `${path}.name`),
    enabled: requiredBoolean(object.enabled, `${path}.enabled`),
  }
}

function requireRecord(value: unknown, path: string): Record<string, unknown> {
  if (!isRecord(value)) {
    throw new Error(`${path} must be a JSON object`)
  }
  return value
}

function optionalRecord(value: unknown, path: string): Record<string, unknown> {
  if (value === undefined) {
    return {}
  }
  return requireRecord(value, path)
}

function optionalArray(value: unknown, path: string): unknown[] {
  if (value === undefined) {
    return []
  }
  if (!Array.isArray(value)) {
    throw new Error(`${path} must be an array`)
  }
  return value
}

function optionalStringArray(value: unknown, path: string): string[] {
  return optionalArray(value, path).map((entry, index) =>
    requiredString(entry, `${path}[${index}]`),
  )
}

function optionalStringRecord(value: unknown, path: string): Record<string, string> {
  const raw = optionalRecord(value, path)
  const result: Record<string, string> = {}
  for (const [key, entry] of Object.entries(raw)) {
    result[key] = requiredString(entry, `${path}.${key}`)
  }
  return result
}

function optionalString(value: unknown, path: string): string | undefined {
  if (value === undefined) {
    return undefined
  }
  return requiredString(value, path)
}

function optionalStringFromKeys(
  object: Record<string, unknown>,
  path: string,
  keys: string[],
): string | undefined {
  for (const key of keys) {
    const value = object[key]
    if (value !== undefined) {
      return requiredString(value, `${path}.${key}`)
    }
  }
  return undefined
}

function requiredString(value: unknown, path: string): string {
  if (typeof value !== "string") {
    throw new Error(`${path} must be a string`)
  }
  return value
}

function optionalNumber(value: unknown, path: string): number | undefined {
  if (value === undefined) {
    return undefined
  }
  if (typeof value !== "number") {
    throw new Error(`${path} must be a number`)
  }
  return value
}

function optionalBoolean(value: unknown, path: string): boolean | undefined {
  if (value === undefined) {
    return undefined
  }
  return requiredBoolean(value, path)
}

function requiredBoolean(value: unknown, path: string): boolean {
  if (typeof value !== "boolean") {
    throw new Error(`${path} must be a boolean`)
  }
  return value
}

