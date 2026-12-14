#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

# Read indirectly by the shared ci_policy_* functions.
# shellcheck disable=SC2034
CI_POLICY_FILE="scripts/ci-policy.toml"
# shellcheck disable=SC2034
readonly CI_POLICY_FILE
# shellcheck source=scripts/lib/ci-policy.sh
source scripts/lib/ci-policy.sh

BURIN_PIPELINE_TEST_TIMEOUT_MS="$(
  ci_policy_integer harn_pipeline_tests test_timeout_ms
)"
readonly BURIN_PIPELINE_TEST_TIMEOUT_MS
readonly HARN_BIN="${HARN:-./Sources/BurinCore/Resources/bin/harn}"
export HARN_SECRET_PROVIDERS=env
BURIN_PIPELINE_INPUT_JSON="$(node scripts/lib/harn-test-pipeline-input.cjs "${ROOT_DIR}")"
export BURIN_PIPELINE_INPUT_JSON

affected_args=()
if [[ -n "${BURIN_HARN_AFFECTED_FROM:-}" ]]; then
  affected_args+=(--affected-from "${BURIN_HARN_AFFECTED_FROM}")
fi

exec "${HARN_BIN}" test Sources/BurinCore/Resources/pipeline-tests/tests/ \
  --timeout "${BURIN_PIPELINE_TEST_TIMEOUT_MS}" \
  --parallel \
  --timing \
  "${affected_args[@]}" \
  "$@"
