#!/usr/bin/env bash
# Run the cross-platform Swift runtime tests on Linux.
#
# SwiftPM's Linux runner is sensitive to broad XCTest invocations in this
# package. Build the XCTest bundle once, list the cases, then run each exact
# XCTest case in its own process with a watchdog. This bounds suite-wide
# shutdown hangs while still surfacing a stable failing test by name.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

source "${SCRIPT_DIR}/ci-resource-limits.sh"

CASE_TIMEOUT_SECONDS="${SWIFT_RUNTIME_TEST_CASE_TIMEOUT_SECONDS:-240}"
CASE_ATTEMPTS="${SWIFT_RUNTIME_TEST_CASE_ATTEMPTS:-3}"
SHARD_ATTEMPTS="${SWIFT_RUNTIME_TEST_SHARD_ATTEMPTS:-2}"
CASE_WORKERS="${SWIFT_RUNTIME_TEST_WORKERS:-1}"
SWIFTPM_ARGS=(--disable-automatic-resolution)
XCTEST_BUNDLE_PATH=""

if [ -n "${SWIFT_RUNTIME_TEST_SCRATCH_PATH:-}" ]; then
  SWIFTPM_ARGS+=(--scratch-path "${SWIFT_RUNTIME_TEST_SCRATCH_PATH}")
fi

require_positive_integer() {
  local name="$1"
  local value="$2"

  if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
    echo "${name} must be a positive integer, got '${value}'" >&2
    exit 2
  fi
}

ensure_xctest_bundle() {
  if [ -n "${XCTEST_BUNDLE_PATH}" ] && [ -x "${XCTEST_BUNDLE_PATH}" ]; then
    return
  fi

  ci_resource_limits_swiftpm build "${SWIFTPM_ARGS[@]}" --build-tests
  local bin_path
  bin_path="$(ci_resource_limits_swiftpm build "${SWIFTPM_ARGS[@]}" --show-bin-path)"
  XCTEST_BUNDLE_PATH="${bin_path}/burinPackageTests.xctest"

  if [ ! -x "${XCTEST_BUNDLE_PATH}" ]; then
    echo "expected XCTest bundle at ${XCTEST_BUNDLE_PATH}" >&2
    exit 2
  fi
}

# Run one shard's cases. The shard body runs inside its own session/process
# group (via setsid when available) so a test that signals its own process
# group — e.g. anything exercising `kill(-pgid, …)` / process-tree teardown —
# cannot escape upward to this runner or sideways to a sibling shard. Each case
# is additionally launched in its own session, so the negative-pgid blast
# radius is bounded to that single case's process tree.
#
# A case that exits via signal (124/137/143 = TERM/KILL/timeout) is retried up
# to CASE_ATTEMPTS; a genuine assertion failure (any other non-zero status) is
# NOT retried and fails immediately. The name of the case in flight is written
# to an in-flight marker file so that if the shard body itself is killed by a
# stray signal, the caller can still name the culprit.
#
# The body also records a propagated case failure in a verdict file before it
# exits. Its own exit status cannot carry that distinction: a case that dies on
# a signal gives the body a status above 128, which is exactly the shape of the
# body itself being signalled. Without the verdict file a crashing test looked
# like runner death, and the caller silently re-ran the entire shard — every
# case in it — before reporting a failure that named no test.
run_exact_case_body() {
  local case_file="$1"
  local inflight_file="$2"
  local verdict_file="$3"

  : > "${verdict_file}"
  CASE_ATTEMPTS="${CASE_ATTEMPTS}" \
    CASE_TIMEOUT_SECONDS="${CASE_TIMEOUT_SECONDS}" \
    XCTEST_BUNDLE_PATH="${XCTEST_BUNDLE_PATH}" \
    WATCHDOG_PATH="${SCRIPT_DIR}/run-with-watchdog.sh" \
    INFLIGHT_FILE="${inflight_file}" \
    VERDICT_FILE="${verdict_file}" \
    bash -c '
      set -uo pipefail
      case_file="$1"
      have_setsid=0
      if command -v setsid >/dev/null 2>&1; then
        have_setsid=1
      fi
      run_xctest_case() {
        local test_case="$1"
        local case_command=("${XCTEST_BUNDLE_PATH}" "${test_case}")
        local credential_dir=""
        local status=0
        # This real canary measures discovery and an opaque grant. XCTest
        # otherwise denies durable credentials by default. Opt in only this
        # child, using an isolated file backend rather than the host keyring.
        if [ "$test_case" = "BurinCoreTests.CredentialPrecedenceTests/testCredentialStageOutcomeNeverCarriesTheCredentialValue" ]; then
          credential_dir="$(mktemp -d -t burin-xctest-credential.XXXXXX)" || return 2
          case_command=(env BURIN_TEST_KEYCHAIN=1 HARN_SECRET_PROVIDERS=file
            "BURIN_HARN_SECRET_STORE_PATH=${credential_dir}/store.json"
            "${case_command[@]}")
        fi
        # Launch the case in its own session so any kill(-pgid, …) it performs
        # (or a SIGTERM-trap teardown it triggers) stays inside the case tree
        # and cannot reach this shard runner or a sibling shard. timeout/the
        # watchdog still bound the wall-clock budget within that session.
        if [ "$have_setsid" -eq 1 ]; then
          if command -v timeout >/dev/null 2>&1; then
            setsid timeout -k 10s "${CASE_TIMEOUT_SECONDS}s" "${case_command[@]}" || status=$?
          else
            setsid "${WATCHDOG_PATH}" "${CASE_TIMEOUT_SECONDS}" "${case_command[@]}" || status=$?
          fi
        elif command -v timeout >/dev/null 2>&1; then
          timeout -k 10s "${CASE_TIMEOUT_SECONDS}s" "${case_command[@]}" || status=$?
        else
          "${WATCHDOG_PATH}" "${CASE_TIMEOUT_SECONDS}" "${case_command[@]}" || status=$?
        fi
        if [ -n "$credential_dir" ]; then
          [[ -d "$credential_dir" && ! -L "$credential_dir" && "${credential_dir##*/}" == burin-xctest-credential.* ]] || return 2
          rm -rf -- "$credential_dir" || return 2
        fi
        return "$status"
      }
      while IFS= read -r test_case; do
        echo "Testing ${test_case}"
        # Record the in-flight case so a stray signal that kills this shard
        # body can still be attributed to the exact case that was running.
        printf "%s\n" "${test_case}" > "${INFLIGHT_FILE}"
        attempt=1
        while true; do
          output_file="$(mktemp -t burin-xctest.XXXXXX)"
          status=0
          run_xctest_case "${test_case}" >"${output_file}" 2>&1 || status=$?
          if [ "$status" -eq 0 ]; then
            rm -f "${output_file}"
            break
          fi
          if { [ "$status" -eq 124 ] || [ "$status" -eq 137 ] || [ "$status" -eq 143 ]; } &&
            [ "$attempt" -lt "${CASE_ATTEMPTS}" ]; then
            echo "Retrying signal/timeout-killed XCTest case (${attempt}/${CASE_ATTEMPTS}, exit ${status}): ${test_case}" >&2
            cat "${output_file}" >&2
            rm -f "${output_file}"
            attempt=$((attempt + 1))
            continue
          fi
          if [ "$status" -gt 128 ]; then
            echo "Crashed XCTest case: ${test_case} (exit ${status}, signal $((status - 128)))" >&2
          else
            echo "Failed XCTest case: ${test_case} (exit ${status})" >&2
          fi
          cat "${output_file}" >&2
          rm -f "${output_file}"
          # Record that this status came from a case, not from the shard body
          # being signalled, so the caller does not re-run the whole shard.
          printf "%s\t%s\n" "${status}" "${test_case}" > "${VERDICT_FILE}"
          exit "$status"
        done
      done < "${case_file}"
      # Clear the marker on clean completion.
      : > "${INFLIGHT_FILE}"
    ' bash "${case_file}"
}

# Run a shard with shard-level signal resilience. If the shard body itself is
# killed by a signal — a stray SIGTERM reaching the runner, the bare
# "Terminated" flake — retry the whole shard up to SHARD_ATTEMPTS, naming the
# case that was in flight.
#
# The body's exit status alone cannot tell that apart from a test case that
# died on a signal, because the body propagates the case's status verbatim and
# a crashed case is also 128+N. The verdict file settles it: the body writes it
# only when a case produced the status. A shard is therefore retried only when
# the body died with no verdict recorded, so a segfaulting test fails the job
# on its own name instead of silently re-running every case in the shard.
run_exact_case_file() {
  local case_file="$1"
  local inflight_file
  local verdict_file
  local attempt=1
  local status=0

  inflight_file="$(mktemp -t burin-xctest-inflight.XXXXXX)"
  verdict_file="$(mktemp -t burin-xctest-verdict.XXXXXX)"
  while true; do
    status=0
    run_exact_case_body "${case_file}" "${inflight_file}" "${verdict_file}" || status=$?
    if [ "$status" -eq 0 ]; then
      rm -f "${inflight_file}" "${verdict_file}"
      return 0
    fi
    if [ -s "${verdict_file}" ]; then
      # A case produced this status. Never retry the shard for it.
      rm -f "${inflight_file}" "${verdict_file}"
      return "$status"
    fi
    if [ "$status" -le 128 ]; then
      # The body exited non-zero without naming a case: propagate as-is.
      rm -f "${inflight_file}" "${verdict_file}"
      return "$status"
    fi
    # Shard body died by signal (status 128+N) with no case verdict recorded.
    local culprit=""
    if [ -s "${inflight_file}" ]; then
      culprit="$(cat "${inflight_file}")"
    fi
    if [ "$attempt" -lt "${SHARD_ATTEMPTS}" ]; then
      echo "Shard runner killed by signal (exit ${status}) while running \"${culprit:-<unknown>}\"; retrying shard (${attempt}/${SHARD_ATTEMPTS})" >&2
      attempt=$((attempt + 1))
      continue
    fi
    echo "Shard runner killed by signal (exit ${status}) after ${SHARD_ATTEMPTS} attempts; last in-flight case: \"${culprit:-<unknown>}\"" >&2
    rm -f "${inflight_file}" "${verdict_file}"
    return "$status"
  done
}

run_exact_case_files_in_parallel() {
  local test_list="$1"
  local shard_dir
  local fail=0
  local pids=()

  shard_dir="$(mktemp -d -t burin-xctest-shards.XXXXXX)"
  awk -v dir="${shard_dir}" -v workers="${CASE_WORKERS}" '
    {
      shard = ((NR - 1) % workers) + 1
      printf "%s\n", $0 >> sprintf("%s/%03d.tests", dir, shard)
    }
  ' "${test_list}"

  for shard_file in "${shard_dir}"/*.tests; do
    [ -s "${shard_file}" ] || continue
    run_exact_case_file "${shard_file}" &
    pids+=("$!")
  done

  for pid in "${pids[@]}"; do
    if ! wait "${pid}"; then
      fail=1
    fi
  done
  rm -rf "${shard_dir}"
  return "${fail}"
}

run_lifecycle_xctest_cases() {
  local test_list="$1"
  local test_class timeout attempts priority_file count status=0
  test_class="$(ci_policy_string swift_linux_lifecycle test_class)"
  timeout="$(ci_policy_integer swift_linux_lifecycle case_timeout_seconds)"
  attempts="$(ci_policy_integer swift_linux_lifecycle case_attempts)"
  [[ "$test_class" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 2
  require_positive_integer "lifecycle case timeout" "$timeout"
  require_positive_integer "lifecycle case attempts" "$attempts"
  priority_file="$(mktemp -t burin-xctest-lifecycle.XXXXXX)"
  awk -v prefix="BurinCoreTests.${test_class}/" 'index($0, prefix) == 1' "$test_list" > "$priority_file"
  count="$(wc -l < "$priority_file" | tr -d '[:space:]')"
  if [ "$count" -eq 0 ]; then
    echo "Linux lifecycle proof discovered zero ${test_class} cases" >&2
    rm -f "$priority_file"
    return 2
  fi
  echo "Linux lifecycle proof: ${count} exact cases, ${timeout}s per case, ${attempts} attempt(s)"
  CASE_TIMEOUT_SECONDS="$timeout" CASE_ATTEMPTS="$attempts" \
    run_exact_case_file "$priority_file" || status=$?
  if [ "$status" -eq 0 ]; then
    awk -v prefix="BurinCoreTests.${test_class}/" 'index($0, prefix) != 1' "$test_list" > "$priority_file"
    cat "$priority_file" > "$test_list"
  fi
  rm -f "$priority_file"
  return "$status"
}

run_listed_xctest_cases() {
  local count=0
  local status=0
  local test_list

  ensure_xctest_bundle
  test_list="$(mktemp -t burin-xctest-list.XXXXXX)"
  "${XCTEST_BUNDLE_PATH}" --list-tests \
    | sed -n 's/^[[:space:]]*\([^[:space:]].*\/test[A-Za-z0-9_]*\)$/\1/p' \
    >"${test_list}"
  count="$(wc -l < "${test_list}" | tr -d '[:space:]')"
  if [ "${count}" -eq 0 ]; then
    echo "no XCTest cases discovered in ${XCTEST_BUNDLE_PATH}" >&2
    exit 2
  fi

  echo "::group::Linux XCTest exact cases"
  run_lifecycle_xctest_cases "${test_list}" || status=$?
  if [ "$status" -eq 0 ] && [ -s "$test_list" ]; then
    run_exact_case_files_in_parallel "${test_list}" || status=$?
  fi
  echo "Listed XCTest cases: ${count}; suite exit status: ${status}"
  echo "::endgroup::"
  rm -f "${test_list}"
  return "${status}"
}

# Swift Testing uses a separate runner and never appears in XCTest's list.
# Ask the already-built package for that framework's cases, then bind every
# compiler identity to a non-skipped execution receipt. Discovery and execution
# both retain the normal SwiftPM resource limits and watchdog.
run_swift_testing_cases() {
  ensure_xctest_bundle
  local discovery="${REPO_ROOT}/.build/linux-swift-testing-discovery.txt"
  local receipt="${REPO_ROOT}/.build/linux-swift-testing-test-results.xml"
  mkdir -p "${REPO_ROOT}/.build"
  rm -f -- "${discovery}" "${receipt}"
  "${SCRIPT_DIR}/run-with-watchdog.sh" "${CASE_TIMEOUT_SECONDS}" \
    ci_resource_limits_swiftpm test "${SWIFTPM_ARGS[@]}" \
    --skip-build --disable-xctest --enable-swift-testing list > "${discovery}" || return "$?"
  if [ ! -s "${discovery}" ]; then
    echo "Swift Testing discovery measured zero tests" >&2
    return 2
  fi
  "${SCRIPT_DIR}/run-with-watchdog.sh" "${CASE_TIMEOUT_SECONDS}" \
    ci_resource_limits_swiftpm test "${SWIFTPM_ARGS[@]}" \
    --skip-build --disable-xctest --enable-swift-testing --xunit-output "${receipt}" || return "$?"
  "${SCRIPT_DIR}/harnw" run \
    "${SCRIPT_DIR}/check-swift-testing-execution.harn" -- "${discovery}" "${receipt}"
}

main() {
  require_positive_integer "SWIFT_RUNTIME_TEST_CASE_TIMEOUT_SECONDS" "${CASE_TIMEOUT_SECONDS}"
  require_positive_integer "SWIFT_RUNTIME_TEST_CASE_ATTEMPTS" "${CASE_ATTEMPTS}"
  require_positive_integer "SWIFT_RUNTIME_TEST_SHARD_ATTEMPTS" "${SHARD_ATTEMPTS}"
  require_positive_integer "SWIFT_RUNTIME_TEST_WORKERS" "${CASE_WORKERS}"

  echo "Linux Swift runtime case timeout: ${CASE_TIMEOUT_SECONDS}s"
  echo "Linux Swift runtime case attempts: ${CASE_ATTEMPTS}"
  echo "Linux Swift runtime shard attempts: ${SHARD_ATTEMPTS}"
  echo "Linux Swift runtime workers: ${CASE_WORKERS}"
  run_listed_xctest_cases
  run_swift_testing_cases
}

# Executed directly in CI; sourced by scripts/tests/ to drive the shard
# attribution paths against stub bundles without a Swift build.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main
fi
