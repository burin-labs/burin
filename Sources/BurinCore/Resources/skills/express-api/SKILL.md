---
name: express-api
description: Express.js REST API with TypeScript. Includes a health-check endpoint and tsx for development with hot reload.
when-to-use: User wants to scaffold an Express.js REST API backend with TypeScript.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Web
icon: server.rack
estimated-minutes: 2
tags: [express, api, rest, typescript, backend, web]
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
  package: express
  registry: npm
  last-known-version: 5.1.0
  last-updated: 2026-03-21
---

# Express REST API scaffolder

Scaffold a new Express.js REST API project with TypeScript from scratch. Create the following structure:

1. Initialize the project with `npm init -y`.
2. Install production deps: `express`.
3. Install dev deps: `typescript`, `@types/express`, `@types/node`, `tsx`.
4. Create `tsconfig.json` with strict mode, ES2022 target, NodeNext module resolution, and `outDir` set to `dist/`.
5. Create `src/index.ts` with:
   - An Express app listening on port 3000 (configurable via `PORT` env var)
   - A `GET /` route returning `{ message: 'Hello, World!' }`
   - A `GET /health` route returning `{ status: 'ok' }`
   - JSON body parsing middleware
   - A console log on startup indicating the port
6. Add scripts to `package.json`:
   - `"dev": "tsx watch src/index.ts"`
   - `"build": "tsc"`
   - `"start": "node dist/index.js"`
7. Create a `.gitignore` with `node_modules/`, `dist/`, and `.env`.

Verify the project starts with `npm run dev`.

## Agent notes

After running the setup steps, the agent must create `tsconfig.json`, `src/index.ts`, and `.gitignore` using file write tools. It should also update `package.json` to add the `dev`/`build`/`start` scripts and set `"type": "module"`. Express 5 is the current stable version and uses promise-based error handling. Use `tsx` (not `ts-node`) for development as it supports ESM natively.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
