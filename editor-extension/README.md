# Burin Code Editor Extension

Opens Burin in the terminal or the Mac app from VS Code, Cursor, VSCodium, and
compatible editors.

## Build

```sh
pnpm install --frozen-lockfile
pnpm run package
```

The package command runs lint, typecheck, tests, and VSIX creation.

## Use

Open the command palette and run `Burin: Open in Terminal`, or select text and run
`Burin: Send Selected Context`.

See [`../docs/editor-extension.md`](../docs/editor-extension.md) for command,
security, ACP bootstrap, and manual QA details.
