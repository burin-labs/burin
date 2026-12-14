# Agent AST capabilities

Harn's native `harness.ast` capability owns agent syntax analysis on the IDE, TUI
and headless surfaces. The legacy `ast.*` namespace on Swift's `host_call` transport
is unsupported.

[Burin's AST projection](../../Sources/BurinCore/Resources/pipelines/lib/host/ast.harn)
anchors project paths and exposes typed symbols, imports, bodies, diagnostics and
symbol rewrites. Each native operation runs once. Unavailable analysis produces an
unavailable result rather than invoking another backend.

Native symbol mutations return rewritten source. Burin commits verified rewrites
through its workspace writer, preserving approvals, native edit effects and cache
invalidation. Parser health remains required before a structural rewrite is committed.
