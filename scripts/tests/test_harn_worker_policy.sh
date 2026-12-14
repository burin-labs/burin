#!/usr/bin/env bash
set -euo pipefail
export HARN_SECRET_PROVIDERS=env

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

node <<'NODE'
const scripts = require("./package.json").scripts
const parallelHarnTests = Object.entries(scripts).filter(
  ([, command]) => command.includes("harnw test") && command.includes("--parallel"),
)
if (parallelHarnTests.length === 0) {
  throw new Error("expected package scripts with parallel Harn tests")
}
const overrides = parallelHarnTests.filter(([, command]) => /(?:^|\s)--jobs(?:\s|=)/.test(command))
if (overrides.length > 0) {
  throw new Error(`Harn auto-sizing is overridden by: ${overrides.map(([name]) => name).join(", ")}`)
}
const envOverrides = parallelHarnTests.filter(([, command]) => command.includes("HARN_TEST_JOBS="))
if (envOverrides.length > 0) {
  throw new Error(
    `parallel Harn scripts must use runtime auto-sizing: ${envOverrides.map(([name]) => name).join(", ")}`,
  )
}
NODE

harn_bin="${HARN:-./scripts/harnw}"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-worker-policy.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

cat > "$tmp_dir/worker-policy.harn" <<'HARN'
pipeline test_worker_policy_one(_task) {
  assert(true)
}

pipeline test_worker_policy_two(_task) {
  assert(true)
}
HARN

# The released CLI reports the scheduling decision only in its labeled header,
# which it prints to an interactive terminal, so the run gets a pseudo-terminal.
# Execution and nonempty coverage are checked separately through its JSON report.
output="$(HARN_TEST_JOBS=1 python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' \
  "$harn_bin" test "$tmp_dir/worker-policy.harn" --parallel --json-out "$tmp_dir/worker-policy.json" 2>&1 | tr -d '\r')"
if ! grep -Eq '^Running tests: 2, files: 1, workers: 1 \(' <<<"$output"; then
  echo "explicit HARN_TEST_JOBS=1 override did not govern a flag-free parallel test invocation" >&2
  printf '%s\n' "$output" >&2
  exit 1
fi

node - "$tmp_dir/worker-policy.json" <<'NODE'
const assert = require("node:assert/strict")
const fs = require("node:fs")
const report = JSON.parse(fs.readFileSync(process.argv[2], "utf8"))
assert.equal(report.suite, "user")
for (const [field, expected] of Object.entries({ total: 2, passed: 2, failed: 0, timed_out: 0, skipped: 0 })) {
  assert.equal(report.summary[field], expected, field)
}
assert.deepEqual(report.cases.map(({ name, outcome }) => ({ name, outcome })).sort((a, b) => a.name.localeCompare(b.name)), [
  { name: "test_worker_policy_one", outcome: "passed" },
  { name: "test_worker_policy_two", outcome: "passed" },
])
NODE

echo "Harn worker policy tests passed"
