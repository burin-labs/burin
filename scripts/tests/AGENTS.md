# Harness test guidance

## Test shape

- Regression tests should prove behavior, not only command text. If a bug came from a toolchain output shape, run the generated command against fake success and failure outputs.
- Include at least one negative case for every verifier acceptance change: empty suite, failing process, unregistered test, or missing deliverable as appropriate.
- Keep focused tests cheap enough for the fast loop, then run the matching script or Harn gate before opening or amending a PR.

## Meter safety

- Tests may assert that no-oracle paired cells share the same effective verifier, checklist, grading mode, semantic rubric, and output contract. They must not assert that hidden verifier text appears in task text.
- Avoid pinning catalog counts or incidental formatting. Assert invariants that protect the meter from false PASS, false FAIL, contamination, or needless wall-clock spend.
