---
name: go-scripting
short: Use idiomatic Go, gofmt/go test, explicit errors, and package-local module boundaries for Go projects.
description: Go project guidance for modules, packages, testing, formatting, and error handling.
when-to-use: The repository contains Go source, go.mod, go.sum, or Go tests.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Go Scripting

Keep Go changes direct and package-oriented.

- Run `gofmt` on edited Go files and prefer scoped `go test ./...` only when the package surface justifies it.
- Return explicit errors; do not hide failures in panics.
- Keep interfaces small and consumer-owned.
- Match existing package names, test table style, and module layout.
- Package-per-directory. Tests live next to source as `*_test.go` in the same package; external tests use `package foo_test`.
- Tests use the standard testing package: `func TestFoo(t *testing.T) { if got != want { t.Fatalf("got %q want %q", got, want) } }`. Table-driven tests are idiomatic.
- Imports are managed by `goimports`; group stdlib and third-party with a blank line between.
- Do not `go get` a new module unless the task requires it. Keep error handling explicit — do not swallow errors with `_ =`.
- Embedding JSON, SQL, or any multi-line text: use a backtick raw string literal `` `...` ``, NOT a `"..."` interpreted literal glued with `+`. A `"..."` literal cannot contain a raw newline (`newline in string`); ``json := `{"a": 1, "b": 2}` `` spanning real line breaks compiles, `"..." + "..."` with a wrapped chunk does not.

## Verification

- `go build ./...`, `go test ./...`, `go test -run TestFoo ./pkg/foo` for focused runs. `go vet ./...` catches common issues.
