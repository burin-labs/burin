# Burin test harnesses

This file documents the patterns Burin tests reach for when they need
something beyond the standard XCTest building blocks — primarily, the
`harn test-bench` substrate.

## When to reach for the testbench

A unit test that doesn't cross the host boundary (no LLM, no real
filesystem mutation, no subprocess, no clock dependence) stays in
plain XCTest. Use the testbench harness when the test needs **any of**:

- A pinned virtual clock so `now_ms()` / sleeps are deterministic.
- Replayed LLM responses with no provider keys, no tokens, no flakiness.
- Filesystem writes that must not leak into the working tree.
- A subprocess invocation that needs to be recorded or sandboxed.
- A deny-by-default network policy so a runaway test can't dial out.
- An event tape — the same canonical artifact the IDE replay surface
  consumes.

## The Swift harness

`Tests/AcceptanceSupport/TestbenchHarness.swift` is a thin wrapper around
`harn test-bench run` that gives Swift tests every CLI flag as a typed
option. The intended shape is short and obvious:

```swift
let harness = try TestbenchHarness()
let result = try harness.run(
    scriptPath: "fixtures/my-script.harn",
    options: .init(
        startAtMs: 1_767_225_600_000,
        llmFixturePath: "fixtures/llm.jsonl",
        fsOverlayRoot: scratchDir.path,
        emitTapePath: tapePath
    )
)
XCTAssertTrue(result.succeeded, result.stderr)
```

Live child-process coverage belongs to the dedicated subprocess-integration
lane. Gate it through the shared acceptance policy, then resolve the runtime
fail-closed so an enabled lane cannot report green without exercising Harn:

```swift
try SubprocessIntegrationTestSupport.requireOptIn()
let binary = try SubprocessIntegrationTestSupport.requireResolved(
    TestbenchHarness.locate(),
    named: "harn"
)
let harness = TestbenchHarness(binaryPath: binary)
```

A plain `make swift-test` keeps to deterministic typed-command contract tests.
`make swift-test-all` sets `BURIN_RUN_HARN_SUBPROCESS_TESTS=1` and also runs the
canonical live-runtime proofs. Run it before a merge, because CI does not.

To opt into those subprocess tests locally, run from the repository root:

```sh
./scripts/fetch-harn.sh
BURIN_RUN_HARN_SUBPROCESS_TESTS=1 make swift-test ARGS='--filter TestbenchHarnessTests'
```

Without the opt-in, live subprocess cases skip; a passing unit-test run does
not prove that they executed. With the opt-in, an unresolved Harn binary is a
test failure, not a skip.

Testbench scratch directories must stay inside the package workspace so
Harn's sandbox treats script writes as in-workspace paths. Use
`TestbenchHarness.makeScratchDir(label:in:teardownOn:)` instead of
`FileManager.default.temporaryDirectory`; it creates
`<packageRoot>/.build/testbench-scratch/<label>-<uuid>/` and removes it
during XCTest teardown.

Worked examples:

- `Tests/BurinCoreTests/TestbenchHarnessTests.swift` — fast policy coverage plus
  eight integration cases covering clock, LLM replay, FS overlay, deny-net,
  event tape, DES runtime, and record-to-replay determinism.
- `Tests/BurinCoreTests/TestbenchEvaluatorPipelineTests.swift` — drives
  the bundled `mode/evaluator.harn` pipeline end-to-end and asserts the
  emitted tape replays byte-identically across reruns.

## JSONL fixture format

The `--llm-fixture` JSONL is the same format `harn run --llm-mock`
consumes. Minimal entry:

```json
{"text": "the model's response"}
```

The full schema (matched patterns, tool calls, token counts, blocks,
synthesized errors) lives in
`crates/harn-vm/src/llm/jsonl.rs` upstream — refer to that when
authoring fixtures that exercise more than a plain text response.

## Tape format

`--emit-tape` writes line-delimited JSON. The first line is a header
record pinning `version`, `harn_version`, `started_at_unix_ms`, and the
script path/argv. Subsequent lines are records with kinds:
`clock_read`, `clock_sleep`, `llm_call`, `file_read`, `file_write`,
`file_delete`, `process_spawn`. Payloads larger than the CAS threshold
spill to `<tape>.cas/` sidecar files. The on-disk schema is documented
upstream at `docs/src/dev/tape-format.md`.

## Bench mode in eval scripts

The `scripts/run-eval.harn` runner exposes `--bench` (default off at the
CLI; default *on* via the burin-portal launcher), which:

1. Resolves `scripts/eval-fixtures/recordings/<eval>.jsonl` and passes
   it via `--llm-mock` to the agent.
2. Sets `HARN_EGRESS_DEFAULT=deny` on the child so pipeline runs reject
   outbound network traffic.

The clock-pinning and FS-overlay axes of full testbench composition
require upstream `harn serve acp` testbench wrapping (cross-repo
follow-up); the env-var slice above is the deterministic substrate the
agent path can adopt today.

`scripts/run-live-evals.harn` defaults to bench mode and exposes `--live`
to opt back into the real-provider, real-network behavior. Missing bench
recordings fail before TUI setup or project mutation, so a stock local run
cannot silently spend tokens. Pair `--live --record` to capture a fresh
recording into `scripts/eval-fixtures/recordings/`.
