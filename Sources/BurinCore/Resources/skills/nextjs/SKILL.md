---
name: nextjs
description: Next.js 15 app with TypeScript, Tailwind CSS, and the App Router. Includes ESLint pre-configured.
when-to-use: User wants to scaffold a Next.js 15 web app with TypeScript, Tailwind, and the App Router.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Web
icon: globe
estimated-minutes: 2
tags: [react, nextjs, typescript, tailwind, web, ssr]
suggested-open-file: app/page.tsx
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
  package: next
  registry: npm
  last-known-version: 15.3.0
  last-updated: 2026-03-21
---

# Next.js project scaffolder

Scaffold a new Next.js 15 project using `create-next-app`. Use the App Router (`app/` directory), TypeScript, Tailwind CSS, and ESLint. Do NOT use the `src/` directory and do not configure a custom import alias. After scaffolding completes, verify the project runs with `npm run dev`.

The generated project should have:

- `app/layout.tsx` with a root layout
- `app/page.tsx` with a starter home page
- `tailwind.config.ts` configured for the `app/` directory
- `next.config.ts` with default settings
- TypeScript strict mode enabled in `tsconfig.json`

If `create-next-app` prompts for any options interactively, the flags passed should suppress all prompts. Make sure the project builds cleanly before considering setup complete.

## Agent notes

`create-next-app` handles all scaffolding including dependency installation. The `--no-src-dir` flag keeps files in the root `app/` directory. After setup, the dev server runs on port 3000 by default. Turbopack is enabled by default in Next.js 15 for dev.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
