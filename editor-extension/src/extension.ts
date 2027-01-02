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
      createTerminal(options) {
        return vscode.window.createTerminal(options)
      },
      showWarningMessage(message) {
        return vscode.window.showWarningMessage(message)
      },
    },
    workspace: {
      get workspaceFolders() {
        return vscode.workspace.workspaceFolders
      },
      getConfiguration(section) {
        return vscode.workspace.getConfiguration(section)
      },
    },
    env: {
      openExternal(uri: HostUri) {
        return vscode.env.openExternal(toVscodeUri(uri))
      },
    },
    Uri: {
      parse(value) {
        return vscode.Uri.parse(value)
      },
    },
  }
}

function toVscodeUri(uri: HostUri): vscode.Uri {
  if (uri instanceof vscode.Uri) {
    return uri
  }
  return vscode.Uri.parse(uri.toString())
}
