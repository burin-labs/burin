#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
RUNNER="${ROOT}/scripts/ci/run-shard-groups.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
cd "${TMP}"

failures=0
check() {
  local label="$1" want_status="$2" want_text="$3" groups="$4"
  local status=0
  SHARD_GROUPS="${groups}" "${RUNNER}" > out.log 2>&1 || status=$?
  if [[ "${status}" -ne "${want_status}" ]] || ! grep -qF -- "${want_text}" out.log; then
    echo "FAIL ${label}: exit ${status} (want ${want_status}), output:" >&2
    sed 's/^/  /' out.log >&2
    failures=$((failures + 1))
  else
    echo "ok ${label}"
  fi
}

check "every group passes" 0 "shard groups passed: 2 of 2" \
  '[{"name":"a","command":"true"},{"name":"b","command":"true"}]'
check "a failing group does not stop the next" 1 "shard groups failed: a (1 of 2)" \
  '[{"name":"a","command":"false"},{"name":"b","command":"touch ran-b"}]'
if [[ ! -f ran-b ]]; then
  echo "FAIL the group after a failure never ran" >&2
  failures=$((failures + 1))
fi
check "a chained failure inside a group fails that group" 1 "shard group a failed" \
  '[{"name":"a","command":"false && true"}]'
check "every failing group is named" 1 "shard groups failed: a c (2 of 3)" \
  '[{"name":"a","command":"exit 3"},{"name":"b","command":"true"},{"name":"c","command":"false"}]'
check "an empty list is refused" 2 "non-empty list" '[]'
check "a non-list is refused" 2 "non-empty list" '{"name":"a","command":"true"}'
check "a group without a command is refused" 2 "no name or no command" '[{"name":"a"}]'
status=0
env -u SHARD_GROUPS "${RUNNER}" > out.log 2>&1 || status=$?
if [[ "${status}" -ne 2 ]]; then
  echo "FAIL unset SHARD_GROUPS: exit ${status} (want 2)" >&2
  failures=$((failures + 1))
else
  echo "ok unset SHARD_GROUPS is refused"
fi

if [[ "${failures}" -ne 0 ]]; then
  echo "${failures} shard group case(s) failed" >&2
  exit 1
fi
echo "run-shard-groups: 8 cases passed"
