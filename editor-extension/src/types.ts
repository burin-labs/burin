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

export interface HostConfiguration {
  get<T>(key: string, defaultValue: T): T
}

export interface BurinExtensionHost {
  l10n: {
    t(message: string): string
  }
  commands: {
    registerCommand(command: string, callback: (...args: unknown[]) => unknown): Disposable
  }
  window: {
    readonly activeTextEditor?: HostTextEditor
    readonly visibleTextEditors: readonly HostTextEditor[]
    createTerminal(options: { name: string; cwd?: string }): HostTerminal
    showWarningMessage(message: string): PromiseLike<string | undefined>
  }
  workspace: {
    readonly workspaceFolders?: readonly HostWorkspaceFolder[]
    getConfiguration(section: string): HostConfiguration
  }
  env: {
    openExternal(uri: HostUri): PromiseLike<boolean>
  }
  Uri: {
    parse(value: string): HostUri
  }
}

export interface BurinExtensionConfig {
  command: string
  nativeUriScheme: string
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
