#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

# shellcheck disable=SC2034
readonly CI_POLICY_FILE="scripts/ci-policy.toml"
# shellcheck source=scripts/lib/ci-policy.sh
source scripts/lib/ci-policy.sh

readonly HARN_BIN="${HARN:-./Sources/BurinCore/Resources/bin/harn}"
export HARN_SECRET_PROVIDERS=env
readonly TEST_ROOT="Sources/BurinCore/Resources/pipeline-tests/tests/"
FULL_SHARDS="$(ci_policy_integer harn_pipeline_tests full_shards)"
readonly FULL_SHARDS
SELECTED_SHARDS="$(ci_policy_integer harn_pipeline_tests pull_request_shards)"
readonly SELECTED_SHARDS
BUDGET_MARGIN_SHARDS="$(ci_policy_integer harn_pipeline_tests budget_margin_shards)"
readonly BUDGET_MARGIN_SHARDS
MAX_PARALLEL="$(ci_policy_integer harn_pipeline_tests max_parallel)"
readonly MAX_PARALLEL
BUDGET_MARGIN_MAX_PARALLEL="$(ci_policy_integer harn_pipeline_tests budget_margin_max_parallel)"
readonly BUDGET_MARGIN_MAX_PARALLEL

affected_from="${BURIN_HARN_AFFECTED_FROM:-}"
if [[ "${1:-}" == "--affected-from" ]]; then
  if [[ -z "${2:-}" || -n "${3:-}" ]]; then
    echo "usage: $0 [--affected-from GIT_REF]" >&2
    exit 2
  fi
  affected_from="$2"
elif [[ -n "${1:-}" ]]; then
  echo "usage: $0 [--affected-from GIT_REF]" >&2
  exit 2
fi

mode="full"
reason="event requires the exhaustive Harn pipeline suite"
test_file_count=""

if [[ -n "${affected_from}" ]]; then
  plan="$("${HARN_BIN}" test "${TEST_ROOT}" --affected-from "${affected_from}" --plan)"
  if ! jq -e --arg base_ref "${affected_from}" --arg test_root "${TEST_ROOT}" '
    (.test_file_count) as $count |
    .schema_version == 1 and
    .kind == "harn.test.affected_plan" and
    .base_ref == $base_ref and
    .requested_targets == [$test_root] and
    (.mode == "selected" or .mode == "full") and
    (.reason | type == "string") and
    ($count | type == "number" and . >= 0 and floor == .) and
    (.test_files | type == "array") and
    (.test_files | all(type == "string" and startswith($test_root))) and
    (.test_files | length == $count and (unique | length) == $count)
  ' <<<"${plan}" >/dev/null; then
    echo "Harn returned an invalid affected-test plan" >&2
    exit 1
  fi
  mode="$(jq -r '.mode' <<<"${plan}")"
  reason="$(jq -r '.reason' <<<"${plan}")"
  test_file_count="$(jq -r '.test_file_count' <<<"${plan}")"
  # A full verdict is authoritative. Do not ask every execution shard to
  # independently recompute affectedness or retain complete Git history.
  if [[ "${mode}" == "full" ]]; then
    affected_from=""
  fi
fi

if [[ "${mode}" == "full" ]]; then
  shard_total="${FULL_SHARDS}"
else
  shard_total="${test_file_count}"
  if ((shard_total > SELECTED_SHARDS)); then
    shard_total="${SELECTED_SHARDS}"
  fi
fi

shard_indices="$(jq -nc --argjson total "${shard_total}" '[range(1; $total + 1)]')"
# Never schedule a margin shard past the affected work. A shard with nothing to
# select fails, because Harn refuses an empty selection: an empty selection is
# otherwise indistinguishable from every test passing. That refusal is right,
# and scheduling the shard was the mistake. Reaching for `--allow-empty` here
# would spend the one guard keeping a measured nothing from reading as a
# measured pass, in the lane where that distinction is the whole product.
#
# The bound is the affected FILE count, not the execution shard total. Those
# are different numbers: the execution lane caps itself at
# `pull_request_shards` for cost, which says nothing about how much work
# exists, and borrowing that cap would halve this lane on every pull request.
budget_margin_shard_total="${BUDGET_MARGIN_SHARDS}"
if [[ "${mode}" != "full" ]] && ((test_file_count < budget_margin_shard_total)); then
  budget_margin_shard_total="${test_file_count}"
fi
readonly budget_margin_shard_total
budget_margin_shard_indices="$(
  jq -nc --argjson total "${budget_margin_shard_total}" '[range(1; $total + 1)]'
)"
result="$(jq -nc \
  --arg mode "${mode}" \
  --arg reason "${reason}" \
  --arg affected_from "${affected_from}" \
  --argjson test_file_count "${test_file_count:-null}" \
  --argjson shard_total "${shard_total}" \
  --argjson shard_indices "${shard_indices}" \
  --argjson budget_margin_shard_total "${budget_margin_shard_total}" \
  --argjson budget_margin_shard_indices "${budget_margin_shard_indices}" \
  --argjson max_parallel "${MAX_PARALLEL}" \
  --argjson budget_margin_max_parallel "${BUDGET_MARGIN_MAX_PARALLEL}" \
  '{
    schema_version: 1,
    kind: "burin.ci.harn_pipeline_plan",
    mode: $mode,
    reason: $reason,
    affected_from: $affected_from,
    test_file_count: $test_file_count,
    shard_total: $shard_total,
    shard_indices: $shard_indices,
    budget_margin_shard_total: $budget_margin_shard_total,
    budget_margin_shard_indices: $budget_margin_shard_indices,
    max_parallel: $max_parallel,
    budget_margin_max_parallel: $budget_margin_max_parallel
  }')"

printf '%s\n' "${result}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    printf 'mode=%s\n' "${mode}"
    printf 'affected_from=%s\n' "${affected_from}"
    printf 'test_file_count=%s\n' "${test_file_count}"
    printf 'shard_total=%s\n' "${shard_total}"
    printf 'shard_indices=%s\n' "${shard_indices}"
    printf 'budget_margin_shard_total=%s\n' "${budget_margin_shard_total}"
    printf 'budget_margin_shard_indices=%s\n' "${budget_margin_shard_indices}"
    printf 'max_parallel=%s\n' "${MAX_PARALLEL}"
    printf 'budget_margin_max_parallel=%s\n' "${BUDGET_MARGIN_MAX_PARALLEL}"
  } >>"${GITHUB_OUTPUT}"
fi
