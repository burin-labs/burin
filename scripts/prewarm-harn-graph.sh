#!/usr/bin/env bash
# Warm the shared content-addressed Harn bytecode cache once before a
# concurrent fan-out of separate `harn test` processes.
#
# Modern Harn user-test suites compile their selected import graph once before
# any case timeout starts. This script does not replace that owning mechanism.
# It avoids duplicating the same cold compilation when the outer Burin test
# runner must still launch several independent Harn processes.
#
# OWNERSHIP -- read this before extending or deleting this script.
#
# This is NOT the primary mechanism for precompiling Harn bytecode. That owner
# already exists: `.github/actions/fetch-harn` runs `harn precompile` for the
# product pipelines plus the shared eval `scripts/lib` and `scripts/tests`
# graph, then restores adjacent artifacts and the runtime cache from
# `actions/cache`. It deliberately excludes package materializations under
# `scripts/**/.harn`, whose content hashes must remain immutable.
#
# The cache and this warmup reduce cross-process startup work. A suite that can
# move into one multi-path `harn test` invocation should do that instead.
set -euo pipefail

cd "$(dirname "$0")/.."

HARN_BIN="${HARN:-./scripts/harnw}"
export HARN_SECRET_PROVIDERS=env

# Any suite in the shared graph warms it for the rest; this one is small and
# its imports reach the common eval/meter modules. The run is filtered to a
# single test so the prewarm costs the graph compile and almost nothing else.
PREWARM_SUITE="${BURIN_HARN_PREWARM_SUITE:-scripts/tests/test_meter_ingest_integrity_harn.harn}"
PREWARM_TEST="${BURIN_HARN_PREWARM_TEST:-test_meter_ingest_rejects_armed_mechanism_inert_summaries}"

# Generous, because absorbing the cold compile is this run's entire job. It is
# serial and outside every child budget, so it cannot starve a sibling.
PREWARM_TIMEOUT_MS="${BURIN_HARN_PREWARM_TIMEOUT_MS:-300000}"

report="$(mktemp "${TMPDIR:-/tmp}/harn-prewarm-report.XXXXXX")"
trap 'rm -f "${report}"' EXIT

output="$("${HARN_BIN}" test "${PREWARM_SUITE}" \
  --filter "${PREWARM_TEST}" \
  --timeout "${PREWARM_TIMEOUT_MS}" \
  --json-out "${report}" 2>&1)" || {
  echo "harn prewarm failed for ${PREWARM_SUITE}" >&2
  printf '%s\n' "${output}" >&2
  exit 1
}

# A filter that matches nothing still exits 0, which would leave the graph
# uncompiled and hand the fan-out back the defect this script exists to remove.
# Require the intended test to have actually run, read from the structured
# report: the human summary line changes wording between Harn releases.
if [[ "$(jq -r '"\(.summary.passed) \(.summary.total)"' "${report}" 2>/dev/null)" != "1 1" ]]; then
  echo "harn prewarm ran no test: '${PREWARM_TEST}' matched nothing in ${PREWARM_SUITE}" >&2
  echo "the module graph is still cold; fix the suite/test names before fanning out" >&2
  printf '%s\n' "${output}" >&2
  exit 1
fi

echo "harn module graph prewarmed via ${PREWARM_SUITE}"
