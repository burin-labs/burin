import path from "node:path"
import type { MessageInput } from "./generated/harn-agents-api/types.gen"

import type {
  BurinExtensionConfig,
  BurinExtensionHost,
  EditorContext,
  EditorContextRange,
  HostSelection,
  JsonObject,
} from "./types"

export function readConfig(host: BurinExtensionHost): BurinExtensionConfig {
  const config = host.workspace.getConfiguration("burin")
  const defaultServerUrl = "http://127.0.0.1:8787"
  const serverUrl = trimTrailingSlash(config.get("serverUrl", defaultServerUrl).trim())
  return {
    serverUrl: serverUrl || defaultServerUrl,
    serverToken: config.get("serverToken", ""),
    command: config.get("command", "burin").trim() || "burin",
    nativeUriScheme: config.get("nativeUriScheme", "burin").trim() || "burin",
    statusPollIntervalSeconds: nonNegativeFiniteNumber(
      config.get("statusPollIntervalSeconds", 15),
      15,
    ),
    includeOpenTabPaths: config.get("includeOpenTabPaths", true),
  }
}

export function collectEditorContext(
  host: BurinExtensionHost,
  config: BurinExtensionConfig = readConfig(host),
): EditorContext {
  const workspaceRoot = host.workspace.workspaceFolders?.[0]?.uri.fsPath ?? null
  const editor = host.window.activeTextEditor
  const currentFile = editor?.document.isUntitled ? null : (editor?.document.uri.fsPath ?? null)
  const currentFileRelative =
    workspaceRoot && currentFile ? relativePathInside(workspaceRoot, currentFile) : currentFile
  const selection =
    editor && !editor.selection.isEmpty ? selectedText(editor.selection, editor) : null
  const visibleFiles = config.includeOpenTabPaths
    ? visibleEditorFiles(host, workspaceRoot, currentFile)
    : []

  return {
    workspaceRoot,
    currentFile,
    currentFileRelative,
    languageId: editor?.document.languageId ?? null,
    selection,
    visibleFiles,
  }
}

export function contextAsJson(context: EditorContext): JsonObject {
  return {
    workspace_root: context.workspaceRoot,
    current_file: context.currentFile,
    current_file_relative: context.currentFileRelative,
    language_id: context.languageId,
    selection: context.selection
      ? {
          text: context.selection.text,
          range: {
            start: {
              line: context.selection.range.start.line,
              character: context.selection.range.start.character,
            },
            end: {
              line: context.selection.range.end.line,
              character: context.selection.range.end.character,
            },
          },
        }
      : null,
    visible_files: context.visibleFiles,
  }
}

export function formatContextPrompt(context: EditorContext): string {
  const lines = ["Editor context from Burin extension:"]
  if (context.workspaceRoot) {
    lines.push(`Workspace: ${context.workspaceRoot}`)
  }
  const currentFile = context.currentFileRelative ?? context.currentFile
  if (currentFile) {
    lines.push(`Current file: ${currentFile}`)
  }
  if (context.languageId) {
    lines.push(`Language: ${context.languageId}`)
  }
  if (context.visibleFiles.length > 0) {
    lines.push(`Visible files: ${context.visibleFiles.join(", ")}`)
  }
  if (context.selection) {
    const { start, end } = context.selection.range
    lines.push(
      `Selection: ${String(start.line)}:${String(start.character)}-${String(end.line)}:${String(end.character)}`,
    )
    // A fence longer than any backtick run in the selection, so selected
    // Markdown cannot close it early.
    const longestRun = Math.max(
      0,
      ...(context.selection.text.match(/`+/g) ?? []).map((run) => run.length),
    )
    const fence = "`".repeat(Math.max(3, longestRun + 1))
    lines.push("")
    lines.push(fence)
    lines.push(context.selection.text)
    lines.push(fence)
  }
  return lines.join("\n")
}

export function contextMessage(context: EditorContext): MessageInput {
  return {
    role: "user",
    parts: [
      {
        type: "text",
        text: formatContextPrompt(context),
        visibility: "public",
      },
      {
        type: "json",
        value: {
          source: "burin-vscode-extension",
          editor_context: contextAsJson(context),
        },
        visibility: "internal",
      },
    ],
    metadata: {
      source: "burin-vscode-extension",
      kind: "editor_context",
    },
  }
}

export function shellQuote(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`
}

function selectedText(
  selection: HostSelection,
  editor: NonNullable<BurinExtensionHost["window"]["activeTextEditor"]>,
) {
  const text = editor.document.getText(selection)
  return {
    text,
    range: oneBasedRange(selection),
  }
}

function oneBasedRange(selection: HostSelection): EditorContextRange {
  return {
    start: {
      line: selection.start.line + 1,
      character: selection.start.character + 1,
    },
    end: {
      line: selection.end.line + 1,
      character: selection.end.character + 1,
    },
  }
}

function visibleEditorFiles(
  host: BurinExtensionHost,
  workspaceRoot: string | null,
  currentFile: string | null,
): string[] {
  const files = new Set<string>()
  for (const editor of host.window.visibleTextEditors) {
    if (editor.document.isUntitled) {
      continue
    }
    const fsPath = editor.document.uri.fsPath
    if (!fsPath || fsPath === currentFile) {
      continue
    }
    files.add(workspaceRoot ? relativePathInside(workspaceRoot, fsPath) : fsPath)
  }
  return [...files].sort()
}

function relativePathInside(root: string, file: string): string {
  const relative = path.relative(root, file)
  if (relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) {
    return file
  }
  return relative.split(path.sep).join("/")
}

function trimTrailingSlash(value: string): string {
  return value.replace(/\/+$/, "")
}

function nonNegativeFiniteNumber(value: unknown, fallback: number): number {
  return typeof value === "number" && Number.isFinite(value) ? Math.max(0, value) : fallback
}
