---
name: t3-stack
description: T3 Stack application with Next.js, tRPC, Prisma, and Tailwind CSS. Full-stack TypeScript with end-to-end type safety.
when-to-use: User wants a full-stack TypeScript app combining Next.js, tRPC, Prisma, and Tailwind CSS.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Full-stack
icon: square.stack.3d.up.fill
estimated-minutes: 3
tags: [t3, nextjs, trpc, prisma, tailwind, typescript, fullstack]
suggested-open-file: src/app/page.tsx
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
  package: create-t3-app
  registry: npm
  last-known-version: 7.38.0
  last-updated: 2026-03-21
---

# T3 Stack project scaffolder

Scaffold a new T3 Stack project using `create-t3-app`. The T3 Stack combines:

- Next.js (App Router) for the framework
- tRPC for type-safe API routes
- Prisma for database ORM
- Tailwind CSS for styling
- TypeScript throughout

Use the `--CI` flag to skip interactive prompts and accept all defaults. After scaffolding:

1. The project will have `src/app/` for pages and layouts.
2. `src/server/` contains the tRPC router and Prisma client.
3. `prisma/schema.prisma` defines the database schema.
4. Environment variables are validated with `@t3-oss/env-nextjs`.

The project uses SQLite by default for development (no external database needed). Run `npm run dev` to start the development server on port 3000. The tRPC playground is available for testing API endpoints during development.

## Agent notes

`create-t3-app` with `--CI` flag accepts all default options without prompting. The project uses SQLite by default (defined in `prisma/schema.prisma`) so no database setup is needed for local development. The app uses Next.js App Router with tRPC integrated via server components. Environment variables are strictly validated — check `.env` and `.env.example` after setup. Dependencies are installed automatically by the scaffolder.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
