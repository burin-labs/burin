import * as vscode from "vscode"

import { activateBurinExtension } from "./app"
import type { BurinExtensionHost, HostUri } from "./types"

export function activate(context: vscode.ExtensionContext): void {
  const extension = activateBurinExtension(vsCodeHost())
  context.subscriptions.push(extension)
}

export function deactivate(): void {
  return
}

function vsCodeHost(): BurinExtensionHost {
  return {
    l10n: vscode.l10n,
    commands: vscode.commands,
    window: {
      get activeTextEditor() {
        return vscode.window.activeTextEditor
      },
      get visibleTextEditors() {
        return vscode.window.visibleTextEditors
      },
      createStatusBarItem() {
        return vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 100)
      },
      createTerminal(options) {
        return vscode.window.createTerminal(options)
      },
      showInformationMessage(message) {
        return vscode.window.showInformationMessage(message)
      },
      showWarningMessage(message) {
        return vscode.window.showWarningMessage(message)
      },
      showErrorMessage(message) {
        return vscode.window.showErrorMessage(message)
      },
      showInputBox(options) {
        return vscode.window.showInputBox(options)
      },
      showQuickPick(items, options) {
        return vscode.window.showQuickPick([...items], options)
      },
      showSaveDialog(options) {
        return vscode.window.showSaveDialog({
          ...options,
          defaultUri: options.defaultUri ? toVscodeUri(options.defaultUri) : undefined,
        })
      },
    },
    workspace: {
      get workspaceFolders() {
        return vscode.workspace.workspaceFolders
      },
      getConfiguration(section) {
        return vscode.workspace.getConfiguration(section)
      },
      fs: {
        writeFile(uri, content) {
          return vscode.workspace.fs.writeFile(toVscodeUri(uri), content)
        },
      },
    },
    env: {
      clipboard: {
        writeText(value) {
          return vscode.env.clipboard.writeText(value)
        },
      },
      openExternal(uri: HostUri) {
        return vscode.env.openExternal(toVscodeUri(uri))
      },
    },
    Uri: {
      parse(value) {
        return vscode.Uri.parse(value)
      },
      file(value) {
        return vscode.Uri.file(value)
      },
    },
    setInterval(callback, ms) {
      return setInterval(callback, ms)
    },
    clearInterval(handle) {
      clearInterval(handle)
    },
  }
}

function toVscodeUri(uri: HostUri): vscode.Uri {
  if (uri instanceof vscode.Uri) {
    return uri
  }
  return vscode.Uri.parse(uri.toString())
}
