import { collectEditorContext, formatContextPrompt, readConfig, shellQuote } from "./context"
import type { BurinExtensionHost, Disposable } from "./types"

export function activateBurinExtension(host: BurinExtensionHost): Disposable {
  const commands = {
    "burin.openTerminal": () => {
      runInTerminal(host, readConfig(host).command)
    },
    "burin.sendSelectedContext": () => {
      sendSelectedContext(host)
    },
    "burin.openNative": () => openNative(host),
  }
  const registered = Object.entries(commands).map(([command, run]) =>
    host.commands.registerCommand(command, run),
  )
  return {
    dispose() {
      for (const command of registered) {
        command.dispose()
      }
    },
  }
}

function sendSelectedContext(host: BurinExtensionHost): void {
  const config = readConfig(host)
  const task = formatContextPrompt(collectEditorContext(host, config))
  runInTerminal(host, `${headlessCommand(config.command)} agent --task ${shellQuote(task)}`)
}

async function openNative(host: BurinExtensionHost): Promise<void> {
  const workspaceRoot = host.workspace.workspaceFolders?.[0]?.uri.fsPath
  // The app does not read "+" as a space, which URLSearchParams would write.
  const query = workspaceRoot ? `?path=${encodeURIComponent(workspaceRoot)}` : ""
  const opened = await host.env.openExternal(
    host.Uri.parse(`${readConfig(host).nativeUriScheme}://open${query}`),
  )
  if (!opened) {
    await host.window.showWarningMessage(host.l10n.t("Could not open the Burin Code native app."))
  }
}

function runInTerminal(host: BurinExtensionHost, command: string): void {
  const cwd = host.workspace.workspaceFolders?.[0]?.uri.fsPath
  const terminal = host.window.createTerminal({ name: "Burin", cwd })
  terminal.show()
  terminal.sendText(command)
}

// `headless` is a subcommand of `burin`. A configured command that is not
// `burin` itself is used as it is.
export function headlessCommand(command: string): string {
  if (command === "burin" || command.endsWith("/burin") || command.endsWith("\\burin.exe")) {
    return `${command} headless`
  }
  return command
}
