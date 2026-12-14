---
name: go-cli
description: Go command-line application with Cobra for subcommands and flags, ready for cross-platform builds.
when-to-use: User wants to scaffold a Go CLI application using Cobra for subcommands and flags.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: CLI
icon: terminal.fill
estimated-minutes: 1
tags: [go, cli, cobra]
suggested-open-file: cmd/root.go
prerequisites:
  - name: Go
    check-command: go version
    version-regex: go(\d+\.\d+\.?\d*)
    min-version: 1.21.0
    install-hint: brew install go
    install-command: brew install go
    docs-url: https://go.dev
    optional: false
version-check:
  package: github.com/spf13/cobra
  registry: go
  last-known-version: 1.8.1
  last-updated: 2026-03-21
---

# Go CLI project scaffolder

Scaffold a Go CLI project using Cobra. Create the following structure:

- `go.mod` initialized with a module name matching the project name.
- `main.go` at the root that calls `cmd.Execute()`.
- `cmd/root.go` with a root Cobra command including a short/long description and a version flag.
- `cmd/version.go` with a `version` subcommand.
- A `.gitignore` for Go projects (ignoring binaries, `vendor/`).

Use Go module conventions. Run `go mod tidy` after adding the Cobra dependency. The project should compile and run successfully with `go run . --help` after setup. Use `cobra` v1.8+ and do not use `cobra-cli` or any code generation tools — write the Go files directly.

## Agent notes

After the setup steps, the agent must create `main.go`, `cmd/root.go`, and `cmd/version.go`. Use `cobra.Command` structs directly — do not use `cobra-cli init`. The `go get` step may need `GOPATH` or `GOMODCACHE` to be writable. Always run `go mod tidy` after writing Go files that import new packages.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
