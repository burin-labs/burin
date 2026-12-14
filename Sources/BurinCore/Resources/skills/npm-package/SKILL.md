---
name: npm-package
description: TypeScript npm package with tsup for bundling and vitest for testing, ready to publish to npm.
when-to-use: User wants to scaffold a publishable TypeScript npm library with tsup and vitest.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Library
icon: shippingbox.fill
estimated-minutes: 2
tags: [npm, typescript, library, package]
suggested-open-file: src/index.ts
prerequisites:
  - name: Node.js
    check-command: node --version
    version-regex: v(\d+\.\d+\.\d+)
    min-version: 18.0.0
    install-hint: brew install node
    install-command: brew install node
    docs-url: https://nodejs.org
    optional: false
version-check:
  package: tsup
  registry: npm
  last-known-version: 8.4.0
  last-updated: 2026-03-21
---

# npm package scaffolder

Scaffold an npm package with TypeScript. Create a modern package structure:

- `package.json` with name, version `0.1.0`, and `type: "module"`. Point the
  `main`/`module`/`types` entry points at `dist/`. Add an `exports` field with a
  `.` entry, `files: ["dist"]`, and scripts for `build`, `test`, `dev`, and
  `prepublishOnly`.
- `tsconfig.json` with strict mode, ES2022 target, NodeNext module/moduleResolution, `declaration: true`, `outDir: "dist"`.
- `tsup.config.ts` configured to build `src/index.ts` with ESM and CJS output, declaration generation, and clean output.
- `vitest.config.ts` with default configuration.
- `src/index.ts` exporting a sample function with JSDoc documentation.
- `test/index.test.ts` with a basic test using vitest `expect`/`describe`/`it`.
- `.gitignore` ignoring `node_modules/`, `dist/`, `coverage/`.

Install `typescript`, `tsup`, and `vitest` as dev dependencies. The package should build with `npm run build` and tests should pass with `npm test`.

## Agent notes

After setup steps, the agent must create `tsconfig.json`, `tsup.config.ts`,
`vitest.config.ts`, `src/index.ts`, `test/index.test.ts`, and `.gitignore`. It
must also update `package.json` with the correct fields: `type`, `main`,
`module`, `types`, `exports`, `files`, and `scripts`. Use `tsup` for dual
CJS/ESM builds. The `prepublishOnly` script should run the build.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
