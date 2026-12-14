#!/usr/bin/env bash
# copy_source_tree copies a live checkout path without the Harn runtime folders
# that sibling processes create and remove during the copy (#10437).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/lib/copy-source-tree.sh
. "${repo_root}/scripts/lib/copy-source-tree.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/copy-source-tree.XXXXXXXX")"
churn_pid=""
churn_stop="${tmp}/stop-churn"
first=""
second=""
stop_churn() {
  if [[ -n "$churn_pid" ]]; then
    : > "$churn_stop"
    wait "$churn_pid" 2>/dev/null || true
    churn_pid=""
  fi
}
cleanup() {
  stop_churn
  [[ -z "$first" ]] || wait "$first" 2>/dev/null || true
  [[ -z "$second" ]] || wait "$second" 2>/dev/null || true
  chmod -R u+rwx "$tmp" 2>/dev/null || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

source_root="${tmp}/source"
mkdir -p "${source_root}/scripts/tests/.harn-tmp" "${source_root}/scripts/lib" \
  "${source_root}/scripts/tests/.harn-state" "${source_root}/scripts/.harn-runs"
printf 'lib\n' >"${source_root}/scripts/lib/a.sh"
printf 'test\n' >"${source_root}/scripts/tests/b.harn"
printf 'top\n' >"${source_root}/top.toml"

# Deterministic: an unreadable folder under .harn-tmp stands in for one that a
# sibling removed mid-walk. A walker that enters it fails; the helper never does.
mkdir -p "${source_root}/scripts/tests/.harn-tmp/harn-test-locked/inner"
chmod 000 "${source_root}/scripts/tests/.harn-tmp/harn-test-locked"
if [[ "$(id -u)" != 0 ]]; then
  if cp -R "${source_root}/scripts" "${tmp}/negative-control" 2>/dev/null; then
    fail "negative control: cp -R walked into the unreadable runtime folder and still succeeded"
  fi
fi
copy_source_tree "$source_root" scripts "${tmp}/out" || fail "copy refused a tree with a busy runtime folder"
[[ "$(cat "${tmp}/out/scripts/lib/a.sh")" == lib ]] || fail "source file was not copied"
[[ "$(cat "${tmp}/out/scripts/tests/b.harn")" == test ]] || fail "test file was not copied"
for runtime in scripts/tests/.harn-tmp scripts/tests/.harn-state scripts/.harn-runs; do
  [[ ! -e "${tmp}/out/${runtime}" ]] || fail "runtime folder ${runtime} was copied"
done
chmod 700 "${source_root}/scripts/tests/.harn-tmp/harn-test-locked"

# Bundled runtime binaries are installed concurrently, not authored Resources.
# Preserve ordinary resources and unrelated bin directories while refusing to
# traverse the exact fetch-owned bundle, including an unreadable live child.
mkdir -p "${source_root}/Sources/BurinCore/Resources/bin/live" \
  "${source_root}/Sources/BurinCore/Resources/pipelines/bin"
printf 'resource\n' >"${source_root}/Sources/BurinCore/Resources/providers.toml"
printf 'authored\n' >"${source_root}/Sources/BurinCore/Resources/pipelines/bin/helper.harn"
printf 'installing\n' >"${source_root}/Sources/BurinCore/Resources/bin/live/harn"
chmod 000 "${source_root}/Sources/BurinCore/Resources/bin/live"
copy_source_tree "$source_root" Sources/BurinCore/Resources "${tmp}/resources-out" \
  || fail "source copy traversed the live generated runtime bundle"
[[ "$(cat "${tmp}/resources-out/Sources/BurinCore/Resources/providers.toml")" == resource ]] \
  || fail "authored resource was not preserved"
[[ "$(cat "${tmp}/resources-out/Sources/BurinCore/Resources/pipelines/bin/helper.harn")" == authored ]] \
  || fail "an unrelated authored bin directory was excluded"
[[ ! -e "${tmp}/resources-out/Sources/BurinCore/Resources/bin" ]] \
  || fail "generated runtime bundle was copied"
chmod 700 "${source_root}/Sources/BurinCore/Resources/bin/live"

# A single file copies to the same relative path.
copy_source_tree "$source_root" top.toml "${tmp}/file-out" || fail "file copy refused"
[[ "$(cat "${tmp}/file-out/top.toml")" == top ]] || fail "file copy content differs"

# A missing source refuses rather than producing an empty copy.
if copy_source_tree "$source_root" absent "${tmp}/absent-out" 2>/dev/null; then
  fail "a missing source path was reported as copied"
fi

# A failing extract end fails the copy even without the caller's pipefail.
mkdir -p "${tmp}/readonly"
chmod 500 "${tmp}/readonly"
if [[ "$(id -u)" != 0 ]]; then
  if (set +o pipefail; copy_source_tree "$source_root" scripts "${tmp}/readonly" 2>/dev/null); then
    fail "an unwritable destination was reported as copied"
  fi
fi

# Concurrent: two copies of the same tree while siblings create and remove
# their own temp folders under .harn-tmp, as parallel Harn tests do.
for index in $(seq 1 200); do
  mkdir -p "${source_root}/scripts/fixtures/f${index}"
  printf '%s\n' "$index" >"${source_root}/scripts/fixtures/f${index}/value"
done
(
  index=0
  while [[ ! -e "$churn_stop" ]]; do
    churn="${source_root}/scripts/tests/.harn-tmp/harn-test-churn${index}"
    mkdir -p "${churn}/a/b" && printf 'x\n' >"${churn}/a/b/f" && rm -rf -- "$churn"
    index=$((index + 1))
  done
) &
churn_pid=$!
for round in 1 2 3 4 5; do
  copy_source_tree "$source_root" scripts "${tmp}/concurrent-a${round}" &
  first=$!
  copy_source_tree "$source_root" scripts "${tmp}/concurrent-b${round}" &
  second=$!
  wait "$first" || fail "concurrent copy A failed in round ${round}"
  wait "$second" || fail "concurrent copy B failed in round ${round}"
  diff -r "${tmp}/concurrent-a${round}" "${tmp}/concurrent-b${round}" >/dev/null \
    || fail "concurrent copies differ in round ${round}"
  [[ ! -e "${tmp}/concurrent-a${round}/scripts/tests/.harn-tmp" ]] \
    || fail "concurrent copy carried the runtime folder in round ${round}"
done
stop_churn

echo "copy_source_tree: all checks passed"
