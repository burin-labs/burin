# Editor extension

The Burin Code editor extension is a VS Code-compatible package for VS Code,
Cursor, VSCodium, and other editors that preserve the VS Code extension API
surface. It opens Burin in the integrated terminal or the Mac app, and can hand
the selected text to a run in the terminal.

## Build and install

```sh
cd editor-extension
pnpm install --frozen-lockfile
pnpm run package
```

The package command runs lint, typecheck, unit tests, and VSIX creation. Install
the generated `burin-code-*.vsix` with the editor's "Install from VSIX" command.
For VS Code-compatible CLIs, the equivalent is:

```sh
code --install-extension editor-extension/burin-code-0.1.0.vsix
cursor --install-extension editor-extension/burin-code-0.1.0.vsix
```

Use the command-palette install flow for editors that do not expose a compatible
CLI install command.

## Commands

| Command | Behavior |
| --- | --- |
| `Burin: Open in Terminal` | Starts `burin.command` in an integrated terminal, in the workspace folder. |
| `Burin: Send Selected Context` | Runs `burin headless agent --task ...` in an integrated terminal, with the active file's path and language, the selected text, and visible tab paths. |
| `Burin: Open in Native App` | Opens the workspace folder in the Mac app through a `burin://open?path=...` link. |

## Settings

| Setting | Default | Notes |
| --- | --- | --- |
| `burin.command` | `burin` | Command that starts Burin in the terminal. |
| `burin.nativeUriScheme` | `burin` | URI scheme registered by the native Burin Code app. |
| `burin.includeOpenTabPaths` | `true` | Sends visible tab paths only, never tab contents. |

## Security behavior

The extension runs nothing until you choose one of its commands, and it opens no
network connection.

- `Send Selected Context` passes the workspace root, active file path, its
  language id, the selected text, and visible tab paths (when
  `burin.includeOpenTabPaths` is on) as the `--task` argument in the integrated
  terminal.
- It passes nothing else from the active file, and no contents of other tabs.

## ACP bootstrap

Editors with a native ACP client can use Harn's ACP adapter:

```sh
harn serve acp path/to/agent.harn
```

If the editor supports authenticated ACP, pass the server key through Harn's
ACP auth flags or environment variables and let the client complete ACP
`authenticate` before `session/new`. Harn owns the ACP wire vocabulary and
generated protocol artifacts; editor clients should consume those generated
schemas instead of hand-writing mirrors of `session/update`,
`session/request_permission`, tool metadata, or extension fields.

For editors that prefer WebSocket transport, use the Harn orchestrator ACP
endpoint:

```text
ws://127.0.0.1:<port>/acp
```

The ACP path is the right integration point for Zed, JetBrains, Neovim, and
other hosts that already mediate file tools themselves. The VS Code extension is
for hosts where the VS Code extension API is the natural context source.

## Manual QA

Run this checklist before publishing a marketplace build:

- VS Code: install the VSIX, open a repository, run `Burin: Open in Terminal`,
  and confirm Burin starts in an integrated terminal in the workspace root.
- VS Code: select text in a file, run `Burin: Send Selected Context`, and
  confirm the run receives the file's path and the selected text.
- Cursor: install the same VSIX and repeat both commands.
- VSCodium: install the same VSIX and repeat both commands.
- Windsurf: install from VSIX through the extension UI and confirm both
  commands work with the APIs that editor exposes.
