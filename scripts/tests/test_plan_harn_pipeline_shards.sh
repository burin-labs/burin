#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${ROOT_DIR}/scripts/tests/lib/git-fixture.sh"
cd "${ROOT_DIR}"

# shellcheck disable=SC2034
readonly CI_POLICY_FILE="scripts/ci-policy.toml"
# shellcheck source=scripts/lib/ci-policy.sh
source scripts/lib/ci-policy.sh
FULL_SHARDS="$(ci_policy_integer harn_pipeline_tests full_shards)"
readonly FULL_SHARDS
BUDGET_MARGIN_SHARDS="$(ci_policy_integer harn_pipeline_tests budget_margin_shards)"
readonly BUDGET_MARGIN_SHARDS
MAX_PARALLEL="$(ci_policy_integer harn_pipeline_tests max_parallel)"
readonly MAX_PARALLEL
BUDGET_MARGIN_MAX_PARALLEL="$(ci_policy_integer harn_pipeline_tests budget_margin_max_parallel)"
readonly BUDGET_MARGIN_MAX_PARALLEL

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-plan-test.XXXXXX")"
trap 'rm -rf -- "${tmp_dir}"' EXIT

if [[ "${1:-}" == "--integration" ]]; then
  if [[ -n "${2:-}" ]]; then
    echo "usage: $0 [--integration]" >&2
    exit 2
  fi
  real_harn="${HARN:-./Sources/BurinCore/Resources/bin/harn}"
  if [[ "${real_harn}" != /* ]]; then
    real_harn="${ROOT_DIR}/${real_harn#./}"
  fi
  plan="$("${real_harn}" test Sources/BurinCore/Resources/pipeline-tests/tests/ \
    --affected-from HEAD --plan)"
  jq -e '
    .schema_version == 1 and
    .kind == "harn.test.affected_plan" and
    .base_ref == "HEAD" and
    .mode == "selected" and
    .requested_targets == ["Sources/BurinCore/Resources/pipeline-tests/tests/"] and
    .test_file_count == 0 and
    .test_files == []
  ' <<<"${plan}" >/dev/null

  HARN="${real_harn}" GITHUB_OUTPUT="${tmp_dir}/real-empty.outputs" \
    scripts/plan-harn-pipeline-shards.sh --affected-from HEAD >"${tmp_dir}/real-empty.json"
  jq -e '.test_file_count == 0 and .shard_total == 0 and .shard_indices == [] and
    .budget_margin_shard_total == 0 and .budget_margin_shard_indices == []' \
    "${tmp_dir}/real-empty.json" >/dev/null
  grep -Fxq 'shard_total=0' "${tmp_dir}/real-empty.outputs"
  grep -Fxq 'budget_margin_shard_total=0' "${tmp_dir}/real-empty.outputs"

  full_repo="${tmp_dir}/full-plan-repo"
  mkdir -p "${full_repo}/suite"
  printf 'pipeline test_noop(_task) {}\n' >"${full_repo}/suite/test_noop.harn"
  git -C "${full_repo}" init -q
  git_fixture_configure "${full_repo}" 'Burin CI Contract' test@example.com
  git -C "${full_repo}" add .
  git -C "${full_repo}" commit -q -m base
  full_base="$(git -C "${full_repo}" rev-parse HEAD)"
  printf 'changed = true\n' >"${full_repo}/policy.toml"
  git -C "${full_repo}" add .
  git -C "${full_repo}" commit -q -m 'change non-Harn input'
  full_plan="$(cd "${full_repo}" && "${real_harn}" test suite/ \
    --affected-from "${full_base}" --plan)"
  jq -e --arg base_ref "${full_base}" '
    .schema_version == 1 and
    .kind == "harn.test.affected_plan" and
    .base_ref == $base_ref and
    .mode == "full" and
    (.reason | type == "string" and length > 0) and
    .requested_targets == ["suite/"] and
    .test_file_count == 1 and
    .test_files == ["suite/test_noop.harn"]
  ' <<<"${full_plan}" >/dev/null

  zero_report="${tmp_dir}/zero-selection.json"
  zero_junit="${tmp_dir}/zero-selection.xml"
  "${real_harn}" test Sources/BurinCore/Resources/pipeline-tests/tests/ \
    --affected-from HEAD --shard-index 1 --shard-total 1 \
    --timeout 120000 --parallel --timing \
    --junit "${zero_junit}" --json-out "${zero_report}" \
    >"${tmp_dir}/zero-selection.out" 2>&1
  jq -e '
    .schemaVersion == 5 and
    .summary.total == 0 and
    .summary.passed == 0 and
    .summary.failed == 0 and
    .cases == []
  ' "${zero_report}" >/dev/null
  grep -Fq 'tests="0"' "${zero_junit}"
  if grep -Fq '<testcase' "${zero_junit}"; then
    echo "zero-selection JUnit report unexpectedly contains a testcase" >&2
    exit 1
  fi

  parity_suite="${tmp_dir}/budget-margin-parity"
  mkdir -p "${parity_suite}"
  check_shard_parity() {
    local shard_total="$1"
    parity_case_total=$((shard_total * 2 + 1))
    parity_minimum_per_shard=$((parity_case_total / shard_total))
    for case_index in $(seq 1 "${parity_case_total}"); do
      printf 'pipeline test_budget_shard_%02d(_task) {}\n' "${case_index}"
    done >"${parity_suite}/test_budget_shard_parity.harn"
    for pass in 1 2; do
      : >"${tmp_dir}/budget-shard-pass-${pass}.tsv"
      for shard_index in $(seq 1 "${shard_total}"); do
        # Each invocation starts from the same source, as isolated Actions
        # workers do; timing feedback cannot change a sibling's partition.
        shard_suite="${tmp_dir}/budget-margin-worker-${pass}-${shard_index}"
        mkdir -p "${shard_suite}"
        cp "${parity_suite}/test_budget_shard_parity.harn" "${shard_suite}/"
        shard_report="${tmp_dir}/budget-shard-${pass}-${shard_index}.json"
        "${real_harn}" test "${shard_suite}/" \
          --shard-index "${shard_index}" \
          --shard-total "${shard_total}" \
          --json-out "${shard_report}" >"${tmp_dir}/budget-shard-${pass}-${shard_index}.out"
        jq -e --argjson minimum "${parity_minimum_per_shard}" '
          .schemaVersion == 5 and
          (.summary.total == $minimum or .summary.total == ($minimum + 1)) and
          .summary.passed == .summary.total and .summary.failed == 0
        ' "${shard_report}" >/dev/null
        jq -r --argjson shard "${shard_index}" \
          '.cases[] | [$shard, (.file | split("/")[-1]), .name] | @tsv' "${shard_report}" \
          >>"${tmp_dir}/budget-shard-pass-${pass}.tsv"
      done
      sort -o "${tmp_dir}/budget-shard-pass-${pass}.tsv" \
        "${tmp_dir}/budget-shard-pass-${pass}.tsv"
    done
    cmp "${tmp_dir}/budget-shard-pass-1.tsv" "${tmp_dir}/budget-shard-pass-2.tsv"
    if [[ "$(wc -l <"${tmp_dir}/budget-shard-pass-1.tsv" | tr -d ' ')" != "${parity_case_total}" ]] \
      || [[ "$(cut -f3 "${tmp_dir}/budget-shard-pass-1.tsv" | sort -u | wc -l | tr -d ' ')" != "${parity_case_total}" ]]; then
      echo "shard union must cover each test exactly once" >&2
      exit 1
    fi
  }
  check_shard_parity "${FULL_SHARDS}"
  check_shard_parity "${BUDGET_MARGIN_SHARDS}"
  echo "pinned Harn planning, zero-selection execution, and isolated shard parity passed"
  exit 0
elif [[ -n "${1:-}" ]]; then
  echo "usage: $0 [--integration]" >&2
  exit 2
fi

fake_harn="${tmp_dir}/harn"
cat >"${fake_harn}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" >"${MOCK_HARN_ARGS_OUT}"
printf '%s\n' "${MOCK_HARN_PLAN}"
EOF
chmod +x "${fake_harn}"

run_plan() {
  local fixture="$1"
  local output="$2"
  local github_output="$3"
  HARN="${fake_harn}" \
    MOCK_HARN_ARGS_OUT="${tmp_dir}/harn.args" \
    MOCK_HARN_PLAN="${fixture}" \
    GITHUB_OUTPUT="${github_output}" \
    scripts/plan-harn-pipeline-shards.sh --affected-from base-sha >"${output}"
}

selected='{"schema_version":1,"kind":"harn.test.affected_plan","base_ref":"base-sha","mode":"selected","reason":"importers selected","requested_targets":["Sources/BurinCore/Resources/pipeline-tests/tests/"],"test_file_count":2,"test_files":["Sources/BurinCore/Resources/pipeline-tests/tests/a.harn","Sources/BurinCore/Resources/pipeline-tests/tests/b.harn"]}'
run_plan "${selected}" "${tmp_dir}/selected.json" "${tmp_dir}/selected.outputs"
jq -e '
  .kind == "burin.ci.harn_pipeline_plan" and
  .mode == "selected" and
  .test_file_count == 2 and
  .shard_total == 2 and
  .shard_indices == [1, 2] and
  .budget_margin_shard_total == 2 and
  .budget_margin_shard_indices == [1, 2]
' "${tmp_dir}/selected.json" >/dev/null
grep -Fxq 'shard_total=2' "${tmp_dir}/selected.outputs"
grep -Fxq 'shard_indices=[1,2]' "${tmp_dir}/selected.outputs"
grep -Fxq 'budget_margin_shard_total=2' "${tmp_dir}/selected.outputs"
grep -Fxq 'budget_margin_shard_indices=[1,2]' "${tmp_dir}/selected.outputs"
if ! awk '
  previous == "--affected-from" && $0 == "base-sha" { base = 1 }
  $0 == "--plan" { plan = 1 }
  { previous = $0 }
  END { exit base && plan ? 0 : 1 }
' "${tmp_dir}/harn.args"; then
  echo "selected planning must request Harn's exact-base dry-run contract" >&2
  exit 1
fi

# One affected file is the shape that reddened four of eight margin shards:
# they were scheduled, selected nothing, and Harn refused the empty selection.
# The margin lane must now schedule exactly the work that exists.
single_selected='{"schema_version":1,"kind":"harn.test.affected_plan","base_ref":"base-sha","mode":"selected","reason":"one importer selected","requested_targets":["Sources/BurinCore/Resources/pipeline-tests/tests/"],"test_file_count":1,"test_files":["Sources/BurinCore/Resources/pipeline-tests/tests/a.harn"]}'
run_plan "${single_selected}" "${tmp_dir}/single.json" "${tmp_dir}/single.outputs"
jq -e '
  .test_file_count == 1 and
  .budget_margin_shard_total == 1 and
  .budget_margin_shard_indices == [1]
' "${tmp_dir}/single.json" >/dev/null
grep -Fxq 'budget_margin_shard_total=1' "${tmp_dir}/single.outputs"

empty_selected='{"schema_version":1,"kind":"harn.test.affected_plan","base_ref":"base-sha","mode":"selected","reason":"nothing changed","requested_targets":["Sources/BurinCore/Resources/pipeline-tests/tests/"],"test_file_count":0,"test_files":[]}'
run_plan "${empty_selected}" "${tmp_dir}/empty.json" "${tmp_dir}/empty.outputs"
jq -e '.test_file_count == 0 and .shard_total == 0 and .shard_indices == [] and
  .budget_margin_shard_total == 0 and .budget_margin_shard_indices == []' \
  "${tmp_dir}/empty.json" >/dev/null
grep -Fxq 'shard_total=0' "${tmp_dir}/empty.outputs"
grep -Fxq 'shard_indices=[]' "${tmp_dir}/empty.outputs"
grep -Fxq 'budget_margin_shard_total=0' "${tmp_dir}/empty.outputs"
grep -Fxq 'budget_margin_shard_indices=[]' "${tmp_dir}/empty.outputs"

full_files="$(jq -nc '[range(1; 24) | "Sources/BurinCore/Resources/pipeline-tests/tests/\(.)"]')"
large_selected="$(jq -nc --argjson files "${full_files}" '{schema_version: 1, kind: "harn.test.affected_plan", base_ref: "base-sha", mode: "selected", reason: "large importer closure", requested_targets: ["Sources/BurinCore/Resources/pipeline-tests/tests/"], test_file_count: ($files | length), test_files: $files}')"
run_plan "${large_selected}" "${tmp_dir}/large-selected.json" "${tmp_dir}/large-selected.outputs"
# A large selection must use both complete partitions, never collapse to one.
jq -e '.mode == "selected" and .shard_total == 4 and .shard_indices == [1, 2, 3, 4] and .budget_margin_shard_total == 2' \
  "${tmp_dir}/large-selected.json" >/dev/null

full="$(jq -nc --argjson files "${full_files}" '{schema_version: 1, kind: "harn.test.affected_plan", base_ref: "base-sha", mode: "full", reason: "changed non-Harn input policy.toml", requested_targets: ["Sources/BurinCore/Resources/pipeline-tests/tests/"], test_file_count: ($files | length), test_files: $files}')"
run_plan "${full}" "${tmp_dir}/full.json" "${tmp_dir}/full.outputs"
# The second control: a full run is never clamped.
jq -e '.mode == "full" and .affected_from == "" and .shard_total == 4 and (.shard_indices | length) == 4 and .budget_margin_shard_total == 2' "${tmp_dir}/full.json" >/dev/null
for mode in selected single empty large-selected full; do
  jq -e --argjson execution "${MAX_PARALLEL}" --argjson margin "${BUDGET_MARGIN_MAX_PARALLEL}" \
    '.max_parallel == $execution and .budget_margin_max_parallel == $margin' \
    "${tmp_dir}/${mode}.json" >/dev/null
  grep -Fxq "max_parallel=${MAX_PARALLEL}" "${tmp_dir}/${mode}.outputs"
  grep -Fxq "budget_margin_max_parallel=${BUDGET_MARGIN_MAX_PARALLEL}" "${tmp_dir}/${mode}.outputs"
done

rm -f "${tmp_dir}/harn.args"
HARN="${fake_harn}" MOCK_HARN_ARGS_OUT="${tmp_dir}/harn.args" MOCK_HARN_PLAN='not used' \
  scripts/plan-harn-pipeline-shards.sh >"${tmp_dir}/event-full.json"
jq -e '.mode == "full" and .affected_from == "" and .test_file_count == null and .shard_total == 4' \
  "${tmp_dir}/event-full.json" >/dev/null
if [[ -e "${tmp_dir}/harn.args" ]]; then
  echo "exhaustive events must not invoke the affected-test planner" >&2
  exit 1
fi

assert_invalid_plan() {
  local fixture="$1"
  local label="$2"
  if run_plan "${fixture}" "${tmp_dir}/${label}.json" "${tmp_dir}/${label}.outputs" \
    2>"${tmp_dir}/${label}.err"; then
    echo "${label} Harn plans must fail closed" >&2
    exit 1
  fi
  grep -Fxq 'Harn returned an invalid affected-test plan' "${tmp_dir}/${label}.err"
}

assert_invalid_plan '{"schema_version":2}' invalid_schema
assert_invalid_plan '{}' missing_plan
assert_invalid_plan "$(jq -c 'del(.test_file_count)' <<<"${empty_selected}")" missing_count
assert_invalid_plan "$(jq -c '.base_ref = "other-sha"' <<<"${selected}")" wrong_base
assert_invalid_plan "$(jq -c --arg target other-suite '.requested_targets = [$target]' <<<"${selected}")" wrong_target
assert_invalid_plan "$(jq -c '.test_files[1] = .test_files[0]' <<<"${selected}")" duplicate_file
assert_invalid_plan "$(jq -c '.test_file_count = 3' <<<"${selected}")" count_mismatch

echo "plan-harn-pipeline-shards.sh: all cases passed"
