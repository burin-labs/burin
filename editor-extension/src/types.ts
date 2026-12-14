export type JsonPrimitive = string | number | boolean | null
export type JsonValue = JsonPrimitive | JsonObject | JsonValue[]

export interface JsonObject {
  [key: string]: JsonValue
}

export interface Disposable {
  dispose(): unknown
}

export interface HostPosition {
  line: number
  character: number
}

export interface HostSelection {
  isEmpty: boolean
  start: HostPosition
  end: HostPosition
}

export interface HostUri {
  fsPath?: string
  toString(): string
}

export interface HostTextDocument {
  uri: HostUri
  fileName: string
  languageId: string
  isUntitled?: boolean
  getText(range?: unknown): string
}

export interface HostTextEditor {
  document: HostTextDocument
  selection: HostSelection
}

export interface HostWorkspaceFolder {
  name: string
  uri: HostUri
}

export interface HostTerminal {
  sendText(text: string): unknown
  show(): unknown
}

export interface HostQuickPickItem {
  label: string
  description?: string
  detail?: string
}

export interface HostStatusBarItem extends Disposable {
  text: string
  tooltip?: unknown
  command?: unknown
  show(): unknown
}

export interface HostConfiguration {
  get<T>(key: string, defaultValue: T): T
}

export interface BurinExtensionHost {
  l10n: {
    t(message: string, ...args: (string | number | boolean)[]): string
  }
  commands: {
    registerCommand(command: string, callback: (...args: unknown[]) => unknown): Disposable
  }
  window: {
    readonly activeTextEditor?: HostTextEditor
    readonly visibleTextEditors: readonly HostTextEditor[]
    createStatusBarItem(): HostStatusBarItem
    createTerminal(options: { name: string; cwd?: string }): HostTerminal
    showInformationMessage(message: string): PromiseLike<string | undefined>
    showWarningMessage(message: string): PromiseLike<string | undefined>
    showErrorMessage(message: string): PromiseLike<string | undefined>
    showInputBox(options: { prompt: string; placeHolder?: string }): PromiseLike<string | undefined>
    showQuickPick<T extends HostQuickPickItem>(
      items: readonly T[],
      options: { placeHolder: string },
    ): PromiseLike<T | undefined>
    showSaveDialog?(options: {
      defaultUri?: HostUri
      filters?: Record<string, string[]>
    }): Promise<HostUri | undefined> | PromiseLike<HostUri | undefined>
  }
  workspace: {
    readonly workspaceFolders?: readonly HostWorkspaceFolder[]
    getConfiguration(section: string): HostConfiguration
    fs?: {
      writeFile(uri: HostUri, content: Uint8Array): PromiseLike<void>
    }
  }
  env: {
    clipboard: {
      writeText(value: string): PromiseLike<void>
    }
    openExternal(uri: HostUri): PromiseLike<boolean>
  }
  Uri: {
    parse(value: string): HostUri
    file?(value: string): HostUri
  }
  setInterval(callback: () => void, ms: number): HostIntervalHandle
  clearInterval(handle: HostIntervalHandle): void
}

/**
 * Opaque polling-timer handle. Produced by {@link BurinExtensionHost.setInterval}
 * and consumed by {@link BurinExtensionHost.clearInterval}; callers never inspect it.
 * The VS Code host backs it with `NodeJS.Timeout`.
 */
export type HostIntervalHandle = ReturnType<typeof setInterval>

export interface BurinExtensionConfig {
  serverUrl: string
  serverToken: string
  command: string
  nativeUriScheme: string
  statusPollIntervalSeconds: number
  includeOpenTabPaths: boolean
}

export interface EditorContextRange {
  start: HostPosition
  end: HostPosition
}

export interface EditorContext {
  workspaceRoot: string | null
  currentFile: string | null
  currentFileRelative: string | null
  languageId: string | null
  selection: {
    text: string
    range: EditorContextRange
  } | null
  visibleFiles: string[]
}
