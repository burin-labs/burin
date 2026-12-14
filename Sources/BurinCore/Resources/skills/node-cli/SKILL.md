---
name: node-cli
description: Node.js command-line tool with Commander for argument parsing and TypeScript for type safety.
when-to-use: User wants to scaffold a Node.js CLI tool with Commander and TypeScript.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: CLI
icon: terminal.fill
estimated-minutes: 2
tags: [node, typescript, cli, commander]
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
  package: commander
  registry: npm
  last-known-version: 13.1.0
  last-updated: 2026-03-21
---

# Node.js CLI project scaffolder

Scaffold a Node.js CLI project using Commander and TypeScript. Create the following structure:

- `package.json` with name, version, `bin` entry pointing to `dist/index.js`, `type: "module"`, and scripts for `build`, `dev`, and `start`.
- `tsconfig.json` with strict mode, ES2022 target, NodeNext module resolution, `outDir: "dist"`.
- `src/index.ts` with a `#!/usr/bin/env node` shebang and Commander program setup (name, description, version, and a sample command).
- `src/commands/hello.ts` with a sample `hello` command implementation.
- `.gitignore` ignoring `node_modules/` and `dist/`.

Install `commander`, `typescript`, `tsx`, and `@types/node`. The CLI should work in development via `npx tsx src/index.ts --help` and in production via `npm run build && node dist/index.js --help`. Use Commander v13+.

## Agent notes

After the setup steps, the agent must create `tsconfig.json`, `src/index.ts` (with shebang), `src/commands/hello.ts`, and `.gitignore`. The `package.json` needs to be updated with `type: module`, a `bin` field, and `build`/`dev` scripts. Use `tsx` for development (no compile step needed) and `tsc` for production builds.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
