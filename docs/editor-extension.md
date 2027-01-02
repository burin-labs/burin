# Editor extension

The Burin Code editor extension is a VS Code-compatible package for VS Code,
Cursor, VSCodium, and other editors that preserve the VS Code extension API
surface. It is intentionally thin: it gathers explicit editor context, talks to
the local Harn/Burin Agents API when one is running, and falls back to the
integrated terminal when no local server is available.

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
| `Burin: Start or Attach Session` | Connects to `burin.serverUrl`; attaches to an existing workspace session or starts a new one. If the API is offline, opens the configured `burin.command` in an integrated terminal. |
| `Burin: New Session` | Creates a workspace and session through the local Agents API, seeding it with current editor context. If the API is offline, opens the TUI terminal fallback. |
| `Burin: Attach Session` | Lists local API sessions for the workspace and marks the chosen session active for later commands. |
| `Burin: Send Selected Context` | Sends the active file metadata, selected text, and visible tab paths to the active session as a task. If the API is offline, runs `burin headless agent --task ...` in an integrated terminal. |
| `Burin: Approve Pending Request` | Lists pending local API permission requests and approves the chosen request. |
| `Burin: Deny Pending Request` | Lists pending local API permission requests and denies the chosen request with an optional reason. |
| `Burin: Copy Session Link` | Copies a `burin://session/...` locator for the active session. |
| `Burin: Share Session Locator` | Copies a JSON locator with session id, server URL, workspace root, and native URI. |
| `Burin: Export Session JSON` | Exports the active session, messages, and event range from the local API to a JSON file. |
| `Burin: Open in Native App` | Opens the workspace folder in the Mac app through a `burin://open?path=...` link. |
| `Burin: Refresh Status` | Refreshes the status bar connection and pending permission count. |

## Settings

| Setting | Default | Notes |
| --- | --- | --- |
| `burin.serverUrl` | `http://127.0.0.1:8787` | Local Harn/Burin Agents API base URL. |
| `burin.serverToken` | empty | Sent as `Authorization: Bearer <token>` when configured. |
| `burin.command` | `burin` | Integrated terminal fallback command. |
| `burin.nativeUriScheme` | `burin` | URI scheme registered by the native Burin Code app. |
| `burin.statusPollIntervalSeconds` | `15` | Set to `0` to disable polling. |
| `burin.includeOpenTabPaths` | `true` | Sends visible tab paths only, never tab contents. |

## Security behavior

The extension sends workspace data only after an explicit command invocation or
status refresh:

- `Start or Attach`, `New Session`, and `Send Selected Context` include the
  workspace root, active file path, active file language id, selected text when
  a selection exists, and visible tab paths when `burin.includeOpenTabPaths` is
  enabled.
- The extension does not send full active-file contents unless those bytes are
  selected in the editor.
- The extension does not send contents of other visible tabs.
- The status bar polls `/health` and `/v1/permission-requests`; it does not send
  file contents.
- `burin.serverToken` is used only for the local API `Authorization` header.
- Terminal fallback starts the configured `burin.command` in the workspace root.
  For selected context fallback, the selected context is passed as the
  `burin headless agent --task` argument in the integrated terminal.

Localhost server use is the default. Binding a Harn/Burin local API outside
loopback should require explicit server-side auth and a clear operator decision;
the extension does not weaken server auth.

## Agents API SDK

The extension's local HTTP client is intentionally thin over Harn's generated
Agents API TypeScript SDK in `editor-extension/src/generated/harn-agents-api`.
Regenerate that directory from Harn's pinned OpenAPI spec instead of adding
hand-written REST endpoint mirrors:

```sh
~/projects/harn/scripts/generate_sdk_clients.sh \
  --language typescript \
  --output-dir /tmp/harn-generated-sdks
```

Copy the generated `typescript/` output into
`editor-extension/src/generated/harn-agents-api/` and keep
`harn-sdk-generation.txt` with the generator metadata. CI compares the
manifest's `openapi_sha256` with the pinned Harn
`crates/harn-serve/openapi.yaml` so a Harn repin or SDK refresh cannot silently
leave stale local Agents API bindings.

## ACP bootstrap

Editors with a native ACP client should prefer Harn's ACP adapter instead of
duplicating the VS Code extension's HTTP client:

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

- VS Code: install the VSIX, open a repository, run `Burin: Start or Attach
  Session` with no local API running, and confirm an integrated Burin terminal
  opens in the workspace root.
- VS Code: start a local Harn/Burin Agents API, set `burin.serverUrl`, run
  `Burin: New Session`, and confirm the status bar shows the short session id.
- VS Code: select text in a file, run `Burin: Send Selected Context`, and
  confirm the server receives current file metadata plus selected text.
- VS Code: create or fixture a pending permission request, run approve and deny
  commands, and confirm `/v1/permission-requests/{id}/respond` records the
  expected decision.
- Cursor: install the same VSIX, repeat start/attach and selected-context smoke
  paths.
- VSCodium: install the same VSIX and repeat the offline terminal fallback.
- Windsurf: install from VSIX through the extension UI and confirm command
  registration, status bar rendering, and terminal fallback work with the APIs
  that editor exposes.
