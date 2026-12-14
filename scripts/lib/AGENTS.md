# Harness library guidance

## Abstraction boundary

- Put reusable eval policy in Harn libraries here. Runners, shell wrappers, JSON catalogs, queue builders, and pack generators should call shared helpers rather than reimplement policy.
- Keep catalog expansion deterministic and side-effect free. `eval_definitions()` should expose the effective definition used by downstream graders, packs, lints, queues, and reports.
- Prefer structured metadata plus one expansion function over repeated command strings. Add a new template kind when a language family has a recurring verifier shape.
- Make errors fail loud on ambiguous declarations, such as setting both a raw `verify` and a generated `verifyTemplate`.

## Robustness

- Treat provider/model quirks, tool dialects, transcript finalization, grading retries, cost accounting, and queue handoff as architectural surfaces. Fix the owning abstraction, not one prompt instance.
- Keep parser/classifier logic semantic where possible. Avoid brittle substring gates unless the string is a stable external contract and tests prove false-positive and false-negative behavior.
- When shell is unavoidable, quote arguments through a helper and test the generated command with fake executables or fixtures.
