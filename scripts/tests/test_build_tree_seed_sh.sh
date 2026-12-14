#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SEED_TOOL="${ROOT}/scripts/build-tree-seed.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
STORAGE="${TMP}/storage"
SOURCE="${TMP}/swift source"
RESTORED="${TMP}/swift restored"
mkdir -p "${SOURCE}/debug" "${RESTORED}"
printf '%s\n' swift-v1 > "${SOURCE}/debug/BurinCore.swiftmodule"
SEED_ENV=(BURIN_BUILD_TREE_SEED_KEY=test-toolchain BURIN_BUILD_TREE_SEED_TEST_COPY="${BURIN_BUILD_TREE_SEED_REAL_TEST_COPY:-1}")

env "${SEED_ENV[@]}" "${SEED_TOOL}" publish swift debug "${SOURCE}" "${STORAGE}"
printf '%s\n' swift-v2 > "${SOURCE}/debug/BurinCore.swiftmodule"
env "${SEED_ENV[@]}" "${SEED_TOOL}" publish swift debug "${SOURCE}" "${STORAGE}"
env "${SEED_ENV[@]}" "${SEED_TOOL}" restore swift debug "${RESTORED}" "${STORAGE}"
grep -Fxq swift-v2 "${RESTORED}/debug/BurinCore.swiftmodule"
test "$(find "${STORAGE}/build-tree-seeds/swift/debug/test-toolchain" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" -eq 1
printf lane-change > "${RESTORED}/debug/BurinCore.swiftmodule"
SNAPSHOT="$(find "${STORAGE}" -name .burin-build-tree-seed -print -quit)"
grep -Fxq swift-v2 "$(dirname "${SNAPSHOT}")/debug/BurinCore.swiftmodule"

# A restore marks the snapshot used, so idle pruning keeps it; an unused one goes.
touch -t 202001010000 "${SNAPSHOT}"
REUSED="${TMP}/swift reused"
mkdir -p "${REUSED}"
env "${SEED_ENV[@]}" "${SEED_TOOL}" restore swift debug "${REUSED}" "${STORAGE}"
status=0; "${SEED_TOOL}" prune-idle "${STORAGE}" 72 || status=$?
test "${status}" -eq 3
touch -t 202001010000 "${SNAPSHOT}"
PRUNED="$("${SEED_TOOL}" prune-idle "${STORAGE}" 72)"
test "${PRUNED#* }" = "$(dirname "${SNAPSHOT}")"
test ! -e "${SNAPSHOT}"
env "${SEED_ENV[@]}" "${SEED_TOOL}" publish swift debug "${SOURCE}" "${STORAGE}"

MISMATCHED="${TMP}/mismatched"
mkdir -p "${MISMATCHED}"
env "${SEED_ENV[@]}" "${SEED_TOOL}" restore swift release "${MISMATCHED}" "${STORAGE}"
test -z "$(find "${MISMATCHED}" -mindepth 1 -print -quit)"
STALE="${STORAGE}/build-tree-seeds/swift/stale"
mkdir -p "${STALE}/.lock"
printf '%s\n' 99999999 > "${STALE}/.lock/pid"
env "${SEED_ENV[@]}" "${SEED_TOOL}" publish swift stale "${SOURCE}" "${STORAGE}"
test ! -e "${STALE}/.lock"
OCCUPIED="${TMP}/occupied"
mkdir -p "${OCCUPIED}"
printf owner > "${OCCUPIED}/sentinel"
env "${SEED_ENV[@]}" "${SEED_TOOL}" restore swift debug "${OCCUPIED}" "${STORAGE}"
test "$(cat "${OCCUPIED}/sentinel")" = owner

SMALL="$(BURIN_BUILD_TREE_SEED_KEY=small BURIN_BUILD_TREE_SEED_TEST_COPY=1 BURIN_BUILD_TREE_SEED_MAX_KIB=1 \
  "${SEED_TOOL}" publish swift debug "${SOURCE}" "${STORAGE}")"
grep -Fq 'exceeds the 1 KiB ceiling' <<< "${SMALL}"
test ! -e "${STORAGE}/build-tree-seeds/swift/debug/small"
BURIN_BUILD_TREE_SEED_KEY=old-toolchain BURIN_BUILD_TREE_SEED_TEST_COPY=1 \
  "${SEED_TOOL}" publish swift release "${SOURCE}" "${STORAGE}" >/dev/null
BURIN_BUILD_TREE_SEED_KEY=new-toolchain BURIN_BUILD_TREE_SEED_TEST_COPY=1 \
  "${SEED_TOOL}" publish swift release "${SOURCE}" "${STORAGE}" >/dev/null
test -z "$(find "${STORAGE}/build-tree-seeds/swift/release/old-toolchain" -name .burin-build-tree-seed -print -quit)"

# An optional-cache cleanup failure cannot undo a safely published snapshot.
BIN="${TMP}/bin"
mkdir -p "${BIN}"
REAL_RM="$(command -v rm)"
printf '%s\n' '#!/usr/bin/env bash' 'if [[ "$*" == *old-toolchain* ]]; then exit 1; fi' \
  "exec \"${REAL_RM}\" \"\$@\"" > "${BIN}/rm"
chmod +x "${BIN}/rm"
BURIN_BUILD_TREE_SEED_KEY=old-toolchain BURIN_BUILD_TREE_SEED_TEST_COPY=1 \
  "${SEED_TOOL}" publish swift retained "${SOURCE}" "${STORAGE}" >/dev/null
WARNING="$(BURIN_BUILD_TREE_SEED_KEY=new-toolchain BURIN_BUILD_TREE_SEED_TEST_COPY=1 PATH="${BIN}:${PATH}" \
  "${SEED_TOOL}" publish swift retained "${SOURCE}" "${STORAGE}" 2>&1)"
grep -Fq 'could not remove obsolete snapshot' <<< "${WARNING}"
test -n "$(find "${STORAGE}/build-tree-seeds/swift/retained/new-toolchain" -name .burin-build-tree-seed -print -quit)"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "${BIN}/cp"
chmod +x "${BIN}/cp"
UNAVAILABLE="$(BURIN_BUILD_TREE_SEED_KEY=no-reflink PATH="${BIN}:${PATH}" \
  "${SEED_TOOL}" publish swift debug "${SOURCE}" "${STORAGE}")"
grep -Fq 'copy-on-write clones are unavailable' <<< "${UNAVAILABLE}"
test -z "$(find "${STORAGE}/build-tree-seeds/swift/debug/no-reflink" -name .burin-build-tree-seed -print -quit)"

# Rust has one compiled-unit owner, rather than a second snapshot mechanism.
if env "${SEED_ENV[@]}" "${SEED_TOOL}" publish rust dev "${SOURCE}" "${STORAGE}" >/dev/null 2>&1; then
  echo 'retired Rust snapshot interface still accepted' >&2
  exit 1
fi
echo "Swift build-tree seed isolation, retention, ceiling and unavailable-clone controls passed"
