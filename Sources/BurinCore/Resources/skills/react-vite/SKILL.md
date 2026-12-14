---
name: react-vite
description: React single-page application powered by Vite with TypeScript. Fast HMR, minimal config, ready for development.
when-to-use: User wants to scaffold a React SPA with Vite and TypeScript.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Web
icon: bolt.fill
estimated-minutes: 1
tags: [react, vite, typescript, spa, web]
suggested-open-file: src/App.tsx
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
  package: vite
  registry: npm
  last-known-version: 6.2.0
  last-updated: 2026-03-21
---

# React + Vite project scaffolder

Scaffold a new React + Vite project using the official `react-ts` template. After creating the project, install dependencies with npm. The resulting project should have:

- `src/App.tsx` as the main component
- `src/main.tsx` as the entry point
- `vite.config.ts` with the React plugin
- TypeScript strict mode in `tsconfig.json`
- `index.html` at the project root

Vite's `react-ts` template includes the React Refresh plugin for fast HMR. Verify the project starts correctly with `npm run dev`. The dev server runs on port 5173 by default.

## Agent notes

Vite scaffolding does not install dependencies automatically — the second step runs `npm install`. The `react-ts` template includes React 19, TypeScript 5.7+, and the Vite React plugin with SWC for fast refresh. No router or state management is included by default.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
