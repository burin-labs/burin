#!/usr/bin/env bash
# Prove how the Linux Swift shard runner attributes a non-zero shard body.
#
# The distinction under test is not cosmetic. A test case that dies on a signal
# hands the shard body a status above 128, which is the same shape as the shard
# body itself being signalled. Treating the two alike re-ran every case in the
# shard on any segfaulting test and then reported a failure that named no test.
#
# Stub bundles stand in for burinPackageTests.xctest, so this runs anywhere
# without a Swift toolchain.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
RUNNER="${REPO_ROOT}/scripts/run-linux-swift-runtime-tests.sh"

mkdir -p "${REPO_ROOT}/.build"
WORK_DIR="$(mktemp -d "${REPO_ROOT}/.build/shard-runner-test.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

failures=0

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# Each stub bundle records one line per invocation so the test can count how
# many times a case actually ran.
make_bundle() {
  local path="$1"
  local body="$2"
  cat >"${path}" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "\${STUB_INVOCATION_LOG}"
${body}
STUB
  chmod +x "${path}"
}

make_case_file() {
  local path="$1"
  shift
  printf '%s\n' "$@" >"${path}"
}

run_shard() {
  # Source the runner so run_exact_case_file is driven directly against a stub
  # bundle. The production entrypoint is unchanged; only `main` is skipped.
  # shellcheck disable=SC1090
  (
    source "${RUNNER}"
    # The runner arms `set -e`; keep it off here so a non-zero shard status is
    # observable instead of aborting this subshell.
    set +e
    # shellcheck disable=SC2034 # Read by the runner functions sourced above.
    XCTEST_BUNDLE_PATH="$1"
    # shellcheck disable=SC2034
    SHARD_ATTEMPTS=2
    # shellcheck disable=SC2034
    CASE_ATTEMPTS=1
    # shellcheck disable=SC2034
    CASE_TIMEOUT_SECONDS=30
    shard_status=0
    run_exact_case_file "$2" || shard_status=$?
    echo "SHARD_STATUS=${shard_status}"
  )
}

# --- A crashing case fails on its own name and never re-runs the shard -------

crash_bundle="${WORK_DIR}/crash.xctest"
# shellcheck disable=SC2016 # The stub body is a script; $1 is its own argument.
make_bundle "${crash_bundle}" '
if [ "$1" = "Suite/testCrashes" ]; then
  kill -SEGV $$
fi
exit 0
'
crash_cases="${WORK_DIR}/crash.tests"
make_case_file "${crash_cases}" "Suite/testFirst" "Suite/testCrashes" "Suite/testLast"

export STUB_INVOCATION_LOG="${WORK_DIR}/crash.invocations"
: >"${STUB_INVOCATION_LOG}"
crash_output="$(run_shard "${crash_bundle}" "${crash_cases}" 2>&1)"

if ! grep -q "SHARD_STATUS=139" <<<"${crash_output}"; then
  fail "a segfaulting case must fail the shard with 139; got: $(grep SHARD_STATUS <<<"${crash_output}")"
fi
if ! grep -q "Crashed XCTest case: Suite/testCrashes (exit 139, signal 11)" <<<"${crash_output}"; then
  fail "the crash must be reported against the case that crashed"
fi
if grep -q "retrying shard" <<<"${crash_output}"; then
  fail "a crashing case must not trigger a whole-shard retry"
fi
first_runs="$(grep -c '^Suite/testFirst$' "${STUB_INVOCATION_LOG}" || true)"
if [ "${first_runs}" -ne 1 ]; then
  fail "the shard must not be re-run: Suite/testFirst executed ${first_runs} times, expected 1"
fi

# --- Negative control: a signalled shard body IS still retried ---------------
#
# Without this the first assertion could pass vacuously by disabling the retry
# path outright, which would reintroduce the bare "Terminated" flake the retry
# exists to absorb.

pgroup_bundle="${WORK_DIR}/pgroup.xctest"
# Record the actual body launched by the owning runner. exec preserves its PID;
# timeout/process wrappers therefore cannot change which process is signalled.
mkdir "${WORK_DIR}/bin"
cat > "${WORK_DIR}/bin/bash" <<'SHIM'
#!/bin/bash
if [ "${1:-}" = "-c" ]; then
  printf '%s\n' "$$" > "${STUB_BODY_PID_FILE}"
fi
exec /bin/bash "$@"
SHIM
chmod +x "${WORK_DIR}/bin/bash"
export STUB_BODY_PID_FILE="${WORK_DIR}/body.pid"
export STUB_SIGNAL_LOG="${WORK_DIR}/body.signals"
# shellcheck disable=SC2016
make_bundle "${pgroup_bundle}" '
attempt="$(wc -l < "${STUB_INVOCATION_LOG}" | tr -d "[:space:]")"
if [ "$1" = "Suite/testSignalsRunner" ] && [ "${attempt}" -le 1 ]; then
  body_pid="$(cat "${STUB_BODY_PID_FILE}")"
  kill -0 "${body_pid}" || exit 51
  kill -TERM "${body_pid}" || exit 52
  printf "%s\n" "${body_pid}" >> "${STUB_SIGNAL_LOG}"
  sleep 5
fi
exit 0
'
pgroup_cases="${WORK_DIR}/pgroup.tests"
make_case_file "${pgroup_cases}" "Suite/testSignalsRunner" "Suite/testAfter"

export STUB_INVOCATION_LOG="${WORK_DIR}/pgroup.invocations"
: >"${STUB_INVOCATION_LOG}"
pgroup_output="$(PATH="${WORK_DIR}/bin:${PATH}" run_shard "${pgroup_bundle}" "${pgroup_cases}" 2>&1)"

if ! grep -q "retrying shard" <<<"${pgroup_output}"; then
  fail "a shard body killed by a signal must still be retried; got: ${pgroup_output}"
fi
if ! grep -q "SHARD_STATUS=0" <<<"${pgroup_output}"; then
  fail "the retried shard must pass; got: $(grep SHARD_STATUS <<<"${pgroup_output}")"
fi
if [ ! -s "${STUB_SIGNAL_LOG}" ] || [ "$(wc -l < "${STUB_SIGNAL_LOG}" | tr -d '[:space:]')" -ne 1 ]; then
  fail "the real child must signal exactly one recorded shard body"
fi
if [ "$(grep -c '^Suite/testSignalsRunner$' "${STUB_INVOCATION_LOG}" || true)" -ne 2 ] ||
   [ "$(grep -c '^Suite/testAfter$' "${STUB_INVOCATION_LOG}" || true)" -ne 1 ]; then
  fail "the signalled body must retry once and reach the final case"
fi

# --- An assertion failure still fails immediately ----------------------------

assert_bundle="${WORK_DIR}/assert.xctest"
# shellcheck disable=SC2016
make_bundle "${assert_bundle}" '
if [ "$1" = "Suite/testFails" ]; then
  exit 1
fi
exit 0
'
assert_cases="${WORK_DIR}/assert.tests"
make_case_file "${assert_cases}" "Suite/testFails" "Suite/testAfter"

export STUB_INVOCATION_LOG="${WORK_DIR}/assert.invocations"
: >"${STUB_INVOCATION_LOG}"
assert_output="$(run_shard "${assert_bundle}" "${assert_cases}" 2>&1)"

if ! grep -q "SHARD_STATUS=1" <<<"${assert_output}"; then
  fail "an assertion failure must propagate verbatim; got: $(grep SHARD_STATUS <<<"${assert_output}")"
fi
if ! grep -q "Failed XCTest case: Suite/testFails (exit 1)" <<<"${assert_output}"; then
  fail "an assertion failure must be reported against its case"
fi
if grep -q "retrying shard" <<<"${assert_output}"; then
  fail "an assertion failure must not trigger a whole-shard retry"
fi

# The credential canary alone opts into a run-owned file store. Its neighbors
# keep the default XCTest denial; no process-global credential authority leaks.
credential_bundle="${WORK_DIR}/credential.xctest"
# shellcheck disable=SC2016
make_bundle "${credential_bundle}" '
if [ "$1" = "BurinCoreTests.CredentialPrecedenceTests/testCredentialStageOutcomeNeverCarriesTheCredentialValue" ]; then
  [ "${BURIN_TEST_KEYCHAIN:-}" = "1" ] || exit 41
  [ "${HARN_SECRET_PROVIDERS:-}" = "file" ] || exit 42
  [ -n "${BURIN_HARN_SECRET_STORE_PATH:-}" ] || exit 43
  [ -d "$(dirname "${BURIN_HARN_SECRET_STORE_PATH}")" ] || exit 44
  printf "%s\n" "${BURIN_HARN_SECRET_STORE_PATH}" > "${STUB_CREDENTIAL_PATH}"
  printf "synthetic fixture data\n" > "${BURIN_HARN_SECRET_STORE_PATH}"
  exit "${STUB_CREDENTIAL_EXIT:-0}"
else
  [ -z "${BURIN_TEST_KEYCHAIN:-}" ] || exit 45
  [ -z "${HARN_SECRET_PROVIDERS:-}" ] || exit 46
  [ -z "${BURIN_HARN_SECRET_STORE_PATH:-}" ] || exit 47
fi
exit 0
'
credential_cases="${WORK_DIR}/credential.tests"
make_case_file "${credential_cases}" "Suite/testBefore" \
  "BurinCoreTests.CredentialPrecedenceTests/testCredentialStageOutcomeNeverCarriesTheCredentialValue" \
  "Suite/testAfter"
export STUB_INVOCATION_LOG="${WORK_DIR}/credential.invocations"
export STUB_CREDENTIAL_PATH="${WORK_DIR}/credential.path"
: >"${STUB_INVOCATION_LOG}"
credential_output="$(
  unset BURIN_TEST_KEYCHAIN HARN_SECRET_PROVIDERS BURIN_HARN_SECRET_STORE_PATH
  run_shard "${credential_bundle}" "${credential_cases}" 2>&1
)"
if ! grep -q "SHARD_STATUS=0" <<<"${credential_output}"; then
  fail "the isolated credential canary and both denied neighbors must run; got: ${credential_output}"
fi
if [ "$(wc -l < "${STUB_INVOCATION_LOG}" | tr -d '[:space:]')" -ne 3 ]; then
  fail "the credential controls must reach all three child invocations"
fi
if [ ! -s "${STUB_CREDENTIAL_PATH}" ]; then
  fail "the credential canary never reached its owned file store"
elif [ -e "$(dirname "$(cat "${STUB_CREDENTIAL_PATH}")")" ]; then
  fail "the canary's exact owned temporary store was not removed"
fi

: >"${STUB_INVOCATION_LOG}"
credential_failure_output="$(
  unset BURIN_TEST_KEYCHAIN HARN_SECRET_PROVIDERS BURIN_HARN_SECRET_STORE_PATH
  export STUB_CREDENTIAL_EXIT=49
  run_shard "${credential_bundle}" "${credential_cases}" 2>&1
)"
if ! grep -q "SHARD_STATUS=49" <<<"${credential_failure_output}"; then
  fail "credential cleanup must preserve the canary failure status"
fi
if [ "$(wc -l < "${STUB_INVOCATION_LOG}" | tr -d '[:space:]')" -ne 2 ]; then
  fail "a failed canary must stop before its final neighbor"
fi
if [ -e "$(dirname "$(cat "${STUB_CREDENTIAL_PATH}")")" ]; then
  fail "a failed canary left its exact owned temporary store behind"
fi

# Both frameworks are reached by the owning entrypoint.
routing_output="$(
  source "${RUNNER}"
  run_listed_xctest_cases() { echo reached-xctest; }
  run_swift_testing_cases() { echo reached-swift-testing; }
  main
)"
if ! grep -q '^reached-xctest$' <<<"${routing_output}" \
  || ! grep -q '^reached-swift-testing$' <<<"${routing_output}"; then
  fail "the Linux entrypoint must reach both test frameworks"
fi

run_swift_testing_probe() {
  (
    source "${RUNNER}"
    set +e
    export REPO_ROOT="${WORK_DIR}/swift-testing"
    ensure_xctest_bundle() { return 0; }
    ci_resource_limits_swiftpm() {
      if [ "${!#}" = list ]; then
        if [ "${STUB_SWIFT_TESTING_MODE}" != empty ]; then
          printf '%s\n' 'BurinCoreTests.ProtectedProfileStoreTests/encryptedRoundTrip()'
        fi
        return 0
      fi
      if [ "${STUB_SWIFT_TESTING_MODE}" = stale ]; then return 0; fi
      printf '%s\n' '<testsuites><testcase classname="BurinCoreTests.ProtectedProfileStoreTests" name="encryptedRoundTrip()"/></testsuites>' \
        > "${REPO_ROOT}/.build/linux-swift-testing-test-results.xml"
      if [ "${STUB_SWIFT_TESTING_MODE}" = fail ]; then return 47; fi
    }
    export -f ci_resource_limits_swiftpm
    status=0
    run_swift_testing_cases || status=$?
    echo "SWIFT_TESTING_STATUS=${status}"
  )
}
export STUB_SWIFT_TESTING_MODE=pass
framework_output="$(run_swift_testing_probe 2>&1)"
if ! grep -q '^SWIFT_TESTING_STATUS=0$' <<<"${framework_output}" \
  || ! grep -q 'Swift Testing: discovered=1' <<<"${framework_output}" \
  || ! grep -q 'Swift tests: observed=1 skipped=0 failed=0 defects=0' <<<"${framework_output}"; then
  fail "Swift Testing must bind its measured positive through the actual runner: ${framework_output}"
fi
for STUB_SWIFT_TESTING_MODE in empty fail stale; do
  framework_output="$(run_swift_testing_probe 2>&1)"
  if grep -q '^SWIFT_TESTING_STATUS=0$' <<<"${framework_output}"; then
    fail "Swift Testing ${STUB_SWIFT_TESTING_MODE} must not pass"
  fi
  if [ "${STUB_SWIFT_TESTING_MODE}" = fail ] \
    && ! grep -q '^SWIFT_TESTING_STATUS=47$' <<<"${framework_output}"; then
    fail "the actual Swift Testing child failure must remain authoritative"
  fi
done

priority_bundle="${WORK_DIR}/priority.xctest"
make_bundle "$priority_bundle" '
if [[ "$1" == BurinCoreTests.DetachedServerLauncherTests/* ]]; then
  exit "${STUB_LIFECYCLE_STATUS:-0}"
fi
exit 0
'
priority_cases="${WORK_DIR}/priority.tests"
run_priority_probe() {
  (
    source "$RUNNER"
    set +e
    XCTEST_BUNDLE_PATH="$priority_bundle"
    CASE_ATTEMPTS=3
    CASE_WORKERS=1
    local status=0
    run_lifecycle_xctest_cases "$priority_cases" || status=$?
    if [ "$status" -eq 0 ]; then
      run_exact_case_files_in_parallel "$priority_cases" || status=$?
    fi
    echo "PRIORITY_STATUS=$status"
  )
}
for STUB_LIFECYCLE_STATUS in 0 124; do
  export STUB_LIFECYCLE_STATUS
  make_case_file "$priority_cases" Suite/testFirst \
    BurinCoreTests.DetachedServerLauncherTests/testServerStopsWhenItsOwnerExits Suite/testLast
  export STUB_INVOCATION_LOG="${WORK_DIR}/priority-${STUB_LIFECYCLE_STATUS}.invocations"
  : > "$STUB_INVOCATION_LOG"
  priority_output="$(run_priority_probe 2>&1)"
  if ! grep -q "^PRIORITY_STATUS=${STUB_LIFECYCLE_STATUS}$" <<<"$priority_output"; then
    fail "lifecycle verdict must propagate: $priority_output"
  fi
  if [ "$(head -n 1 "$STUB_INVOCATION_LOG")" != BurinCoreTests.DetachedServerLauncherTests/testServerStopsWhenItsOwnerExits ]; then
    fail "lifecycle proof must run before unrelated cases"
  fi
  expected_runs=1
  if [ "$STUB_LIFECYCLE_STATUS" -eq 0 ]; then expected_runs=3; fi
  if [ "$(wc -l < "$STUB_INVOCATION_LOG" | tr -d '[:space:]')" -ne "$expected_runs" ]; then
    fail "lifecycle failure must not retry or start unrelated cases; success must retain the full suite"
  fi
done
make_case_file "$priority_cases" Suite/testFirst
priority_output="$(run_priority_probe 2>&1)"
if ! grep -q '^PRIORITY_STATUS=2$' <<<"$priority_output" \
  || ! grep -q 'discovered zero' <<<"$priority_output"; then
  fail "missing lifecycle cases must refuse the proof"
fi

if [ "${failures}" -ne 0 ]; then
  echo "${failures} assertion(s) failed" >&2
  exit 1
fi

echo "OK: Linux Swift shard runner preserves failure attribution and isolates credential canary authority"
