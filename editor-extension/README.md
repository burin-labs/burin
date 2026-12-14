# Burin Code Editor Extension

VS Code-compatible extension for starting or attaching local Burin/Harn coding
sessions from VS Code, Cursor, VSCodium, and compatible editors.

## Build

```sh
pnpm install --frozen-lockfile
pnpm run package
```

The package command runs lint, typecheck, tests, and VSIX creation.

## Use

Open the command palette and run `Burin: Start or Attach Session`. The extension
uses `burin.serverUrl` when a local Agents API is available and falls back to an
integrated terminal running `burin` when it is not.

See [`../docs/editor-extension.md`](../docs/editor-extension.md) for command,
security, ACP bootstrap, and manual QA details.
