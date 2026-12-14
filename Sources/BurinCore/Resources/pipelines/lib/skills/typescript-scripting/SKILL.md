---
name: typescript-scripting
short: Use strict TypeScript, boundary validation, existing package scripts, and framework-local conventions for TS/JS projects.
description: TypeScript and JavaScript project guidance for strict types, package scripts, tests, and module conventions.
when-to-use: The repository contains TypeScript, JavaScript, package.json, or frontend/backend Node tooling.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# TypeScript Scripting

Applies to both TypeScript and JavaScript projects. Prefer existing package scripts and local lint rules over ad hoc commands.

## Types and conventions

- Keep strict types intact; do not add `any` or type assertions unless the local codebase already requires that escape hatch.
- Do not widen types to `any` to silence an error; derive the correct type from the surrounding API.
- Validate inputs at process/API boundaries with the validation library already in use.
- Match the repository's module system, formatting, and test runner.
- Scope dependency changes to the package being edited.
- Import order: external packages, then internal modules with matching relative or path-alias style. ESLint typically enforces no `any`, no `as` casts, and explicit return types in strict repos — check the local config before assuming.

## Layout and tests

- Source under `src/`, tests alongside as `*.test.ts` or in `__tests__/` — match the repo's pattern.
- Common test frameworks: Vitest (`import { test, expect } from "vitest"`) and Jest (`test("name", () => {})`). Match the repo's package.json `devDependencies`.

## Verification

- Run the existing scripts: `npm test`, `npm run typecheck`, `npm run lint`.
- For a focused test: `npx vitest run src/foo.test.ts -t "pattern"` or `npx jest path/to/file -t "pattern"`.
